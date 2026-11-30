"""One-step training of ContactGNN: the recipe of the engine's trainer (Sources/NeuralPhysicsTrainer/Train.swift).

Adam with a cosine rate from `lr` to `lr_end`, the gradient norm clipped to 1, the Huber loss (width `huber`, in
normalised units) over moving bodies, GNS velocity noise on the history. 8 fixed validation batches (no noise) every
`val_every` steps: the masked MSE and the rmse of dv and dw·r in m/s. Checkpoints in the app's weights format
(model.save: what GNNWeightPack reads) plus the optimiser's state; a run resumes from its latest.

Batches are built on CPU workers (features.build_graphs: numpy over flat arrays, no loop over bodies) while the GPU
steps; each arrives as one Graph of pinned tensors and moves to the GPU in one go.

    python train.py --data /vol/data/piles-1 --run /vol/runs/cloud-gnn-1 [--steps 50000] [--workers 8] [--device cuda]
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

import data as data_lib
import features
import model as model_lib

STOP = False


def _stop(*_):
    global STOP
    STOP = True


class Batches(torch.utils.data.IterableDataset):
    """An endless stream of training batches: each worker its own Sampler (seeded by the run's seed, the step it
    starts at and its id), the dataset's files memory-mapped in each worker."""

    def __init__(self, root, split, graphs, seed, scale, noise):
        self.root, self.split, self.graphs, self.seed, self.scale, self.noise = root, split, graphs, seed, scale, noise

    def __iter__(self):
        info = torch.utils.data.get_worker_info()
        wid = info.id if info else 0
        dataset = data_lib.Dataset(self.root)
        sampler = data_lib.Sampler(dataset, self.split, self.graphs, seed=self.seed * 1009 + wid)
        rng = np.random.default_rng(self.seed * 7919 + wid)
        while True:
            picks = sampler.next_picks()
            keys = sorted({p[0] for p in picks})
            yield features.build_graphs({k: dataset.episode(k) for k in keys}, {k: dataset.contacts(k) for k in keys},
                                        {k: dataset.constants(k) for k in keys}, [(p[0], p[1]) for p in picks],
                                        scale=self.scale, noise=self.noise, rng=rng)


def huber_loss(out, g, delta):
    a = (out - g.targets).abs()
    h = torch.where(a < delta, 0.5 * a * a, delta * (a - 0.5 * delta))
    return (g.moving[:, None] * h).sum() / torch.clamp(g.moving.sum() * 6, min=1)


def masked_mse(out, g):
    d = out - g.targets
    return (g.moving[:, None] * d * d).sum() / torch.clamp(g.moving.sum() * 6, min=1)


def forward(model, g):
    return model(g.nodes, g.edges, g.senders, g.receivers, g.incoming_starts, g.incoming, g.incoming_table)


def validate(model, batches, target_std):
    """(masked MSE in normalised units, rmse dv m/s, rmse dw·r m/s) over the fixed batches."""
    model.eval()
    loss = sv = sw = n = 0.0
    with torch.no_grad():
        for g in batches:
            out = forward(model, g)
            loss += masked_mse(out, g).item()
            d = (out - g.targets) * target_std * g.moving[:, None]
            sq = d * d
            sv += sq[:, :3].sum().item()
            sw += sq[:, 3:].sum().item()
            n += g.moving.sum().item()
    model.train()
    return loss / max(len(batches), 1), math.sqrt(sv / max(3 * n, 1)), math.sqrt(sw / max(3 * n, 1))


def main(argv=None, on_checkpoint=None):
    """`on_checkpoint`: called after each checkpoint is written (modal_app: commits the Volume)."""
    p = argparse.ArgumentParser()
    p.add_argument("--data", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--steps", type=int, default=50_000)
    p.add_argument("--graphs", type=int, default=16)
    p.add_argument("--lr", type=float, default=3e-4)
    p.add_argument("--lr-end", type=float, default=1e-6)
    p.add_argument("--noise-linear", type=float, default=0.003)
    p.add_argument("--noise-angular", type=float, default=0.03)
    p.add_argument("--huber", type=float, default=1.0)
    p.add_argument("--width", type=int, default=128)
    p.add_argument("--rounds", type=int, default=8)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--val-every", type=int, default=2500)
    p.add_argument("--checkpoint-every", type=int, default=5000)
    p.add_argument("--log-every", type=int, default=50)
    p.add_argument("--workers", type=int, default=14)
    p.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu")
    p.add_argument("--normaliser-from", default=None, help="a weights file whose normaliser to use instead of fitting one")
    a = p.parse_args(argv)

    run = Path(a.run)
    (run / "checkpoints").mkdir(parents=True, exist_ok=True)
    torch.manual_seed(a.seed)
    device = torch.device(a.device)
    dataset = data_lib.Dataset(a.data)
    config = {"width": a.width, "rounds": a.rounds}

    # Resume, or start: the normaliser fitted over 256 noise-free graphs (BatchLoader.fitNormaliser) or taken.
    model = model_lib.ContactGNN(a.width, a.rounds).to(device)
    optimiser = torch.optim.Adam(model.parameters(), lr=a.lr)
    start = 0
    latest = run / "latest.txt"
    if latest.exists():
        start = int(latest.read_text().strip())
        loaded, _, normaliser = model_lib.load(run / "checkpoints" / f"{start}.safetensors")
        model.load_state_dict(loaded.state_dict())
        optimiser.load_state_dict(torch.load(run / "checkpoints" / f"{start}.optimizer.pt", map_location=device))
        print(f"resuming {run.name} at step {start}")
    elif a.normaliser_from:
        normaliser = data_lib.normaliser_from_metadata(a.normaliser_from)
    else:
        t0 = time.time()
        normaliser = data_lib.fit_normaliser(dataset, "train", graphs=256, graphs_per_batch=a.graphs, seed=a.seed)
        print(f"normaliser fitted over 256 graphs in {time.time() - t0:.1f} s")
    (run / "normaliser.json").write_text(json.dumps(normaliser))
    (run / "config.json").write_text(json.dumps({**vars(a), "network": config}, indent=2, default=str))
    target_std = torch.tensor(normaliser["targetStd"], dtype=torch.float32, device=device)

    # Validation: 8 fixed batches of the val split, no noise.
    vsampler = data_lib.Sampler(dataset, "val", a.graphs, seed=12345)
    validation = []
    for _ in range(8):
        picks = vsampler.next_picks()
        keys = sorted({q[0] for q in picks})
        validation.append(features.build_graphs({k: dataset.episode(k) for k in keys}, {k: dataset.contacts(k) for k in keys},
                                                {k: dataset.constants(k) for k in keys}, [(q[0], q[1]) for q in picks],
                                                scale=normaliser).to(device))

    noise = features.Noise(a.noise_linear, a.noise_angular) if a.noise_linear > 0 or a.noise_angular > 0 else None
    # (batch_size None: each item is already a whole batch; Graph.pin_memory pins its tensors.)
    stream = torch.utils.data.DataLoader(Batches(a.data, "train", a.graphs, a.seed * 100_003 + start, normaliser, noise),
                                         batch_size=None, num_workers=a.workers, pin_memory=device.type == "cuda",
                                         prefetch_factor=4 if a.workers else None, persistent_workers=a.workers > 0)
    log = open(run / "log.jsonl", "a")

    def write_log(entry):
        log.write(json.dumps(entry) + "\n")
        log.flush()

    def checkpoint(step):
        model_lib.save(model, config, normaliser, run / "checkpoints" / f"{step}.safetensors", contacts="narrow")
        torch.save(optimiser.state_dict(), run / "checkpoints" / f"{step}.optimizer.pt")
        latest.write_text(str(step))
        if on_checkpoint:
            on_checkpoint()

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    print(f"run {run.name}: {len(dataset.seeds('train'))} training episodes, steps {start} to {a.steps}, "
          f"{a.graphs} graphs a batch, {a.workers} workers, {device}")
    step = start
    window, count, t_wait, t_step = 0.0, 0, 0.0, 0.0
    t_window = time.time()
    validated = -1
    batches = iter(stream)
    model.train()
    while step < a.steps and not STOP:
        lr = a.lr_end + 0.5 * (a.lr - a.lr_end) * (1 + math.cos(math.pi * step / max(a.steps, 1)))
        for group in optimiser.param_groups:
            group["lr"] = lr
        t0 = time.time()
        g = next(batches).to(device)
        t1 = time.time()
        out = forward(model, g)
        loss = huber_loss(out, g, a.huber) if a.huber > 0 else masked_mse(out, g)
        optimiser.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        optimiser.step()
        window += loss.item()   # (one sync a step: the loss for the log)
        t2 = time.time()
        t_wait += t1 - t0
        t_step += t2 - t1
        count += 1
        step += 1
        if step % a.log_every == 0 or step == a.steps:
            seconds = time.time() - t_window
            entry = {"step": step, "loss": window / count, "lr": lr, "graphsPerSecond": count * a.graphs / seconds,
                     "msPerStep": 1000 * seconds / count, "msWaitingForData": 1000 * t_wait / count,
                     "msGPUStep": 1000 * t_step / count}
            print(f"step {step}  loss {entry['loss']:.5f}  lr {lr:.2e}  {entry['graphsPerSecond']:.0f} graphs/s  "
                  f"{entry['msPerStep']:.1f} ms/step (data {entry['msWaitingForData']:.1f}, step {entry['msGPUStep']:.1f})")
            write_log(entry)
            window, count, t_wait, t_step = 0.0, 0, 0.0, 0.0
            t_window = time.time()
        if a.val_every > 0 and step % a.val_every == 0:
            v, dv, dw = validate(model, validation, target_std)
            print(f"step {step}  val loss {v:.5f}  rmse dv {dv:.4f} m/s  rmse dw·r {dw:.4f} m/s")
            write_log({"step": step, "valLoss": v, "rmseDv": dv, "rmseDw": dw})
            validated = step
            t_window = time.time()
        if a.checkpoint_every > 0 and step % a.checkpoint_every == 0:
            checkpoint(step)
    if validated != step:
        v, dv, dw = validate(model, validation, target_std)
        print(f"step {step}  val loss {v:.5f}  rmse dv {dv:.4f} m/s  rmse dw·r {dw:.4f} m/s")
        write_log({"step": step, "valLoss": v, "rmseDv": dv, "rmseDw": dw})
    checkpoint(step)
    print(("stopped" if STOP else "done") + f" at step {step}, checkpoint written")


if __name__ == "__main__":
    main()
