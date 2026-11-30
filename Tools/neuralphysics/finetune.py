"""Rollout fine-tuning (the pushforward trick) on the Warp port's network rollouts: the recipe of the engine's
`finetune` (Sources/NeuralPhysicsTrainer/Finetune.swift), with PyTorch for the network and the losses.

Each step: one group of `graphs` training episodes' worlds (a `layout.Batch` with its Stepper and Rollout, built once),
each world loaded at a random row and unrolled k steps by the network itself (no gradient, ONE k a step for every
world, k in 0..depth), then one step is trained from where that left the bodies, toward the episode's true next row
(`losses.corrective_targets`), with a penalty on the overlap the predicted step makes. The depth grows over the run.
Rest items (a share): a row of the episode's last `rest-rows`, sleepers woken where they lie, velocities zeroed.
.claude/plans/neural-p1-5.md has the decisions (groups instead of the pool, one k a step, MLX's Adam).

    python finetune.py --from runs/gnn-2/checkpoints/10000.safetensors --data datasets/piles-1 --worlds worlds/piles-1 \
        --run runs/rest-a-cloud --steps 6000 --rest-share 0.25 --rest-weight 10 --val-every 1000
"""
from __future__ import annotations

import argparse
import json
import math
import signal
import time
from pathlib import Path

import numpy as np
import torch
import warp as wp

import data as data_lib
import losses
import model as model_lib
import train
import validate as validate_lib
from physics.rollout import Rollout

STOP = False
HORIZONS = validate_lib.HORIZONS         # (the validation's, so a test can shorten it)
REST_STEPS = validate_lib.REST_STEPS


def _stop(*_):
    global STOP
    STOP = True


class MLXAdam(torch.optim.Optimizer):
    """MLX's Adam (the Mac's runs used it): no bias correction. m = b1 m + (1-b1) g; v = b2 v + (1-b2) g^2;
    p -= lr m / (sqrt(v) + eps). The state starts at zero."""

    def __init__(self, params, lr=1e-3, betas=(0.9, 0.999), eps=1e-8):
        super().__init__(params, dict(lr=lr, betas=betas, eps=eps))

    @torch.no_grad()
    def step(self, closure=None):
        loss = None
        if closure is not None:
            with torch.enable_grad():
                loss = closure()
        for group in self.param_groups:
            b1, b2 = group["betas"]
            for p in group["params"]:
                if p.grad is None:
                    continue
                state = self.state[p]
                if not state:
                    state["exp_avg"] = torch.zeros_like(p)
                    state["exp_avg_sq"] = torch.zeros_like(p)
                m, v = state["exp_avg"], state["exp_avg_sq"]
                m.mul_(b1).add_(p.grad, alpha=1 - b1)
                v.mul_(b2).addcmul_(p.grad, p.grad, value=1 - b2)
                p.addcdiv_(m, v.sqrt().add_(group["eps"]), value=-group["lr"])
        return loss


class Group:
    """`graphs` training episodes' worlds as one batch, with its Stepper and Rollout (buffers sized once), and per
    world its episode (state, flags, grab, motion u) and the bodies' constants."""

    def __init__(self, seeds, dataset, worlds_dir, device, model, normaliser, torch_device):
        self.seeds = list(seeds)
        self.batch, self.stepper, self.eps = validate_lib.build_batch(dataset, worlds_dir, self.seeds, device)
        self.rollout = Rollout(self.batch, self.stepper, model, normaliser, torch_device)
        self.constants = np.concatenate([np.asarray(dataset.constants(s), np.float32) for s in self.seeds])
        self.steps = [e.steps for e in self.eps]
        self.worlds = len(self.seeds)

    def draw_rows(self, rng, k, rest_share, rest_rows):
        """(rows [W], rest [W] bool) for an unroll of k steps: a row with row + k + 1 <= T; a rest world's in the
        episode's last `rest_rows` (no draw without rest items: the runs before them keep their sequence)."""
        rows = np.zeros(self.worlds, np.int64)
        rest = np.zeros(self.worlds, bool)
        for j, T in enumerate(self.steps):
            if rest_share > 0 and rng.random() < rest_share:
                rest[j] = True
                lo = max(T - rest_rows - k - 1, 0)
                rows[j] = lo + rng.integers(max(T - k - lo, 1))
            else:
                rows[j] = rng.integers(max(T - k, 1))
        return rows, rest

    def load(self, rows, rest):
        self.rollout.load(*validate_lib.episode_rows(self.eps, rows), rows, wake=rest)

    def targets(self, collected, rest_targets="correct"):
        """After `begin` (every world at its row t_j): (targets [n,6] m/s and rad/s, drift [n], at_rest [n]) toward
        the episodes' rows t_j + 1, from the window's poses and u(t)."""
        roll, n = self.rollout, self.batch.counts["bodies"]
        t = roll.rows
        now = np.concatenate([np.asarray(e.state[r]) for e, r in zip(self.eps, t)])
        nxt = np.concatenate([np.asarray(e.state[r + 1]) for e, r in zip(self.eps, t)])
        flags = np.concatenate([np.asarray(e.flags[r + 1]) for e, r in zip(self.eps, t)])
        pos, rot = roll.window_pos.numpy()[:n], roll.window_rot.numpy()[:n]
        u_now = roll.window_u.numpy()[2][:n]
        targets, drift = losses.corrective_targets(pos, rot, u_now, now, nxt)
        rest = losses.at_rest(flags)
        if rest_targets == "stop":
            targets = losses.stop_targets(targets, u_now, rest)
        return targets, drift, rest


def _pick_seeds(rng, train_seeds, count, taken, others):
    """`count` distinct train seeds not in `taken` (every seed in a group); if too few, not in `others` (the other
    groups' only)."""
    pool = [s for s in train_seeds if s not in taken]
    if len(pool) < count:
        pool = [s for s in train_seeds if s not in others]
    if len(pool) < count:
        raise SystemExit(f"finetune: {len(train_seeds)} training episodes, {count} needed")
    return [pool[i] for i in rng.choice(len(pool), size=count, replace=False)]


def _sync(device):
    if device.type == "cuda":
        torch.cuda.synchronize()


def main(argv=None, on_checkpoint=None):
    """`on_checkpoint`: called after each checkpoint is written (modal_app: commits the Volume)."""
    global STOP
    STOP = False
    p = argparse.ArgumentParser()
    p.add_argument("--from", dest="source", required=True, help="the checkpoint to fine-tune (a .safetensors file)")
    p.add_argument("--data", required=True)
    p.add_argument("--worlds", required=True, help="the folder of <dataset>-<seed>.safetensors worlds files")
    p.add_argument("--run", required=True)
    p.add_argument("--steps", type=int, default=10_000)
    p.add_argument("--graphs", type=int, default=16)
    p.add_argument("--lr", type=float, default=3e-5)
    p.add_argument("--lr-end", type=float, default=1e-6)
    p.add_argument("--depth-start", type=int, default=4)
    p.add_argument("--depth-end", type=int, default=16)
    p.add_argument("--huber", type=float, default=1.0)
    p.add_argument("--penetration", type=float, default=0.1)
    p.add_argument("--tolerance", type=float, default=0.003)
    p.add_argument("--drift", type=float, default=0.5)
    p.add_argument("--rest-share", type=float, default=0.0)
    p.add_argument("--rest-rows", type=int, default=150)
    p.add_argument("--rest-weight", type=float, default=1.0)
    p.add_argument("--rest-targets", choices=["correct", "stop"], default="correct")
    p.add_argument("--groups", type=int, default=8)
    p.add_argument("--rebuild-every", type=int, default=64)
    p.add_argument("--val-every", type=int, default=500)
    p.add_argument("--checkpoint-every", type=int, default=1000)
    p.add_argument("--seed", type=int, default=7)
    p.add_argument("--device", default=None, help="the warp device (default: warp's preferred)")
    p.add_argument("--torch-device", default=None)
    p.add_argument("--val-episodes", type=int, default=8)
    p.add_argument("--rest-episodes", type=int, default=24)
    a = p.parse_args(argv)

    wp.config.quiet = True
    device = a.device or str(wp.get_preferred_device())
    tdev = torch.device(a.torch_device or ("cuda" if torch.cuda.is_available() else "cpu"))
    torch.manual_seed(a.seed)
    rng = np.random.default_rng(a.seed)

    run = Path(a.run).expanduser()
    (run / "checkpoints").mkdir(parents=True, exist_ok=True)
    source = Path(a.source).expanduser()
    model, config, normaliser = model_lib.load(source)
    contacts = model.contacts
    model.to(tdev)
    params = list(model.parameters())
    from_step = int(source.stem) if source.stem.isdigit() else 0
    (run / "normaliser.json").write_text(json.dumps(normaliser))
    (run / "config.json").write_text(json.dumps({"network": config, "from": str(source)}, indent=2))
    (run / "finetune.json").write_text(json.dumps({
        "from": str(source), "fromStep": from_step, "data": str(a.data), "worlds": str(a.worlds), "steps": a.steps,
        "graphs": a.graphs, "lr": a.lr, "lrEnd": a.lr_end, "depthStart": a.depth_start, "depthEnd": a.depth_end,
        "huber": a.huber, "penetration": a.penetration, "tolerance": a.tolerance, "drift": a.drift,
        "restShare": a.rest_share, "restRows": a.rest_rows, "restWeight": a.rest_weight, "restTargets": a.rest_targets,
        "groups": a.groups, "rebuildEvery": a.rebuild_every, "valEvery": a.val_every,
        "checkpointEvery": a.checkpoint_every, "seed": a.seed, "valEpisodes": a.val_episodes,
        "restEpisodes": a.rest_episodes}, indent=2, sort_keys=True))
    log = open(run / "log.jsonl", "a")

    def write_log(entry):
        log.write(json.dumps(entry) + "\n")
        log.flush()

    dataset = data_lib.Dataset(a.data)
    train_seeds = dataset.seeds("train")
    val_seeds = dataset.seeds("val")
    scales = losses.Scales(normaliser, tdev)
    optimiser = MLXAdam(params, lr=a.lr)

    t0 = time.perf_counter()
    groups: list[Group] = []
    for _ in range(a.groups):
        taken = {s for g in groups for s in g.seeds}
        groups.append(Group(_pick_seeds(rng, train_seeds, a.graphs, taken, taken), dataset, a.worlds, device, model,
                            normaliser, tdev))
    print(f"{len(groups)} groups of {a.graphs} episodes in {time.perf_counter() - t0:.1f} s")

    def validate(step):
        t = time.perf_counter()
        if a.val_episodes <= 0 and a.rest_episodes <= 0:
            return
        v = validate_lib.validate_all(model, normaliser, dataset, a.worlds, val_seeds[:a.val_episodes],
                                      val_seeds[:a.rest_episodes], device, tdev, HORIZONS, REST_STEPS)
        print(validate_lib.line(step, v, time.perf_counter() - t), flush=True)
        write_log({"step": step, **v})

    def checkpoint(step):
        model_lib.save(model, config, normaliser, run / "checkpoints" / f"{step}.safetensors", contacts=contacts)
        torch.save(optimiser.state_dict(), run / "checkpoints" / f"{step}-optimizer.pt")
        (run / "latest.txt").write_text(str(step))
        if on_checkpoint:
            on_checkpoint()

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    print(f"run {run.name}: fine-tuning from {source.name}, {a.steps} steps, depth {a.depth_start} to {a.depth_end}, "
          f"{len(groups)} groups of {a.graphs}, warp {device}, torch {tdev}", flush=True)
    validate(0)

    w = {"loss": 0.0, "huber": 0.0, "penetration": 0.0, "count": 0, "dropped": 0, "bodies": 0, "k": 0, "resting": 0,
         "rest_items": 0, "physics": 0.0, "features": 0.0, "network": 0.0, "train": 0.0}
    t_window = time.perf_counter()
    step, last_validated = 0, 0
    checked_targets = False
    pc = time.perf_counter
    while step < a.steps and not STOP:
        progress = step / max(a.steps - 1, 1)
        depth = int(round(a.depth_start + progress * (a.depth_end - a.depth_start)))
        lr = a.lr_end + 0.5 * (a.lr - a.lr_end) * (1 + math.cos(math.pi * step / max(a.steps, 1)))

        group = groups[int(rng.integers(len(groups)))]
        roll = group.rollout
        k = int(rng.integers(0, depth + 1))
        rows, rest = group.draw_rows(rng, k, a.rest_share, a.rest_rows)
        t = pc()
        group.load(rows, rest)
        w["physics"] += pc() - t
        model.eval()
        for _ in range(k):                     # (Rollout.step, its parts timed)
            t = pc()
            c = roll.begin()
            t1 = pc()
            g = roll.graphs(c, scale=normaliser)
            t2 = pc()
            out = roll.predict(g)
            t3 = pc()
            roll.move(out, g.moving.numpy())
            roll.finish()
            t4 = pc()
            w["physics"] += (t1 - t) + (t4 - t3)
            w["features"] += t2 - t1
            w["network"] += t3 - t2
        t = pc()
        c = roll.begin()
        w["physics"] += pc() - t
        t = pc()
        targets, drift, at_rest = group.targets(c, a.rest_targets)
        g = roll.graphs(c, scale=normaliser, targets=targets)
        weights, keep, counts = losses.item_weights(g.moving.numpy(), drift, group.constants[:, 12], at_rest, a.drift,
                                                    a.rest_weight)
        g.moving = torch.from_numpy(keep)
        w["features"] += pc() - t

        t = pc()
        g = g.to(tdev)
        weights = torch.from_numpy(weights).to(tdev)
        if not checked_targets:
            with torch.no_grad():
                pen = losses.penetration(g.targets, g, scales, a.tolerance).item()
            print(f"penetration penalty of the targets: {pen:.5f}", flush=True)
            write_log({"step": step, "penetrationOfTargets": pen})
            checked_targets = True
        model.train()
        out = train.forward(model, g)
        h = losses.huber(out, g, weights, a.huber)
        pn = losses.penetration(out, g, scales, a.tolerance)
        loss = h + a.penetration * pn
        optimiser.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(params, 1.0)
        for pg in optimiser.param_groups:
            pg["lr"] = lr
        optimiser.step()
        w["loss"] += loss.item()
        w["huber"] += h.item()
        w["penetration"] += pn.item()
        _sync(tdev)
        w["train"] += pc() - t
        w["count"] += 1
        w["k"] += k
        w["bodies"] += counts["bodies"]
        w["dropped"] += counts["dropped"]
        w["resting"] += counts["resting"]
        w["rest_items"] += int(rest.sum())
        step += 1

        if a.rebuild_every > 0 and step % a.rebuild_every == 0:
            old = groups.pop(0)
            taken = {s for g_ in groups for s in g_.seeds} | set(old.seeds)
            others = {s for g_ in groups for s in g_.seeds}
            seeds = _pick_seeds(rng, train_seeds, a.graphs, taken, others)
            del old
            groups.append(Group(seeds, dataset, a.worlds, device, model, normaliser, tdev))
        if step % 50 == 0 or step == a.steps:
            n = w["count"]
            seconds = pc() - t_window
            entry = {"step": step, "loss": w["loss"] / n, "huber": w["huber"] / n, "penetration": w["penetration"] / n,
                     "depth": depth, "meanK": w["k"] / n, "dropped": w["dropped"] / max(w["bodies"], 1),
                     "atRest": w["resting"] / max(w["bodies"] - w["dropped"], 1),
                     "restItems": w["rest_items"] / (n * a.graphs), "lr": lr, "msPerStep": 1000 * seconds / n,
                     "msRolloutPhysics": 1000 * w["physics"] / n, "msFeatures": 1000 * w["features"] / n,
                     "msNetwork": 1000 * w["network"] / n, "msTrain": 1000 * w["train"] / n}
            print(f"step {step}  loss {entry['loss']:.5f}  huber {entry['huber']:.5f}  penetration "
                  f"{entry['penetration']:.5f}  depth {depth} (mean {entry['meanK']:.1f})  dropped "
                  f"{100 * entry['dropped']:.1f}%  at rest {100 * entry['atRest']:.0f}% (rest items "
                  f"{100 * entry['restItems']:.0f}%)  lr {lr:.2e}  {entry['msPerStep']:.0f} ms/step (physics "
                  f"{entry['msRolloutPhysics']:.0f} features {entry['msFeatures']:.0f} network "
                  f"{entry['msNetwork']:.0f}; train {entry['msTrain']:.0f})", flush=True)
            if not math.isfinite(entry["loss"]):
                print("warning: the loss isn't finite", flush=True)
            write_log(entry)
            w.update({key: 0 if isinstance(val, int) else 0.0 for key, val in w.items()})
            t_window = pc()
        if a.val_every > 0 and step % a.val_every == 0:
            validate(step)
            last_validated = step
            t_window = pc()
        if a.checkpoint_every > 0 and step % a.checkpoint_every == 0:
            checkpoint(step)
    if last_validated != step:
        validate(step)
    checkpoint(step)
    print(("stopped" if STOP else "done") + f" at step {step}, checkpoint written", flush=True)


if __name__ == "__main__":
    main()
