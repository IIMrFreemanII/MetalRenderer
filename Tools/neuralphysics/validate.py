"""Rollout validation on the Warp port: Finetune.swift's `validate` (drop and settled errors) and RestTest.swift's
`restTest`, each batched (one `layout.Batch` per test), for a network's weights.

    python validate.py --checkpoint ~/MetalRendererNeuralPhysics/runs/gnn-2/checkpoints/10000.safetensors \
        --data ~/MetalRendererNeuralPhysics/datasets/piles-1 --worlds ~/MetalRendererNeuralPhysics/worlds/piles-1

Gate 1 of .claude/plans/neural-p1-5.md: these numbers against the Mac's for the same weights.
"""
from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import numpy as np
import torch
import warp as wp

import data as data_lib
import features
import model as model_lib
from physics import narrow
from physics.layout import Batch, World
from physics.rollout import DT, Rollout
from physics.step import Stepper

ASLEEP, DISABLED = 1, 4
GYRATION = 0.15                      # PhysicsWorld.gyration
HORIZONS = (10, 60, 120)             # the drop's, and the settled pile's two
SETTLED_ROW = 300
REST_STEPS = 120


def world_path(dataset, worlds_dir, seed) -> Path:
    """The worlds file of an episode: `<dataset name>-<seed>.safetensors` in `worlds_dir` (non-far)."""
    return Path(worlds_dir).expanduser() / f"{Path(dataset.root).name}-{seed}.safetensors"


def build_batch(dataset, worlds_dir, seeds, device=None):
    """(Batch, Stepper, episodes) of the worlds of `seeds` (a seed may repeat: a world each)."""
    worlds = [World.load(world_path(dataset, worlds_dir, s)) for s in seeds]
    batch = Batch.build(worlds, device=device)
    eps = [dataset.episode(s) for s in seeds]
    for w, e in enumerate(eps):
        assert int(batch.host["body_count"][w]) == e.bodies, f"seed {seeds[w]}: the world's bodies differ from the episode's"
    return batch, Stepper(batch, narrow.narrow_phase), eps


def episode_rows(eps, rows):
    """(state [n,13], flags [n], grab [W,8], window u [3,n,6]) of the episodes at their rows, worlds' bodies in a
    row: what Rollout.load takes (Rollout.add's: the window's u from rows row-2 ... row of the episode's motion)."""
    state = np.concatenate([e.state[r] for e, r in zip(eps, rows)])
    flags = np.concatenate([e.flags[r] for e, r in zip(eps, rows)])
    grab = np.stack([np.asarray(e.grab[r], np.float32).reshape(8) for e, r in zip(eps, rows)])
    u = np.concatenate([np.stack([e.motion[0][max(r - 2 + k, 0)] for k in range(3)]) for e, r in zip(eps, rows)], axis=1)
    return state, flags, grab, u


# ---------------------------------------------------------------------------------------------- drop and settled

def drop_and_settled(model, normaliser, dataset, worlds_dir, seeds, device=None, torch_device="cpu",
                     horizons=HORIZONS, settled_row=SETTLED_ROW):
    """(drop10, settled60, settled120) of Finetune.swift's validate: for each seed two worlds, one from row 0 (the
    drop) and one from `settled_row` (a settled pile; only if row + the last horizon is in the episode), in one batch
    at their own rows, no wake. The error at horizon d of a world at row r: the mean over its bodies not disabled in
    the episode's row r + d of |position - true position| / max(radius, 1e-3); the result: the mean over those worlds,
    the drop's at horizons[0], the settled ones' at horizons[1], horizons[2]."""
    steps = max(horizons)
    picks = [(s, row) for s in seeds for row in (0, settled_row) if row + steps <= dataset.episode(s).steps]
    if not picks:
        return 0.0, 0.0, 0.0
    batch, stepper, eps = build_batch(dataset, worlds_dir, [p[0] for p in picks], device)
    rows = [p[1] for p in picks]
    roll = Rollout(batch, stepper, model, normaliser, torch_device)
    roll.load(*episode_rows(eps, rows), np.array(rows))
    bf, bc = batch.host["body_first"], batch.host["body_count"]
    radius = np.maximum(batch.constants[:, 12], np.float32(1e-3))

    def error(row, d):
        total, n = 0.0, 0
        for w, (e, r) in enumerate(zip(eps, rows)):
            if r != row:
                continue
            sl = slice(int(bf[w]), int(bf[w] + bc[w]))
            ok = (e.flags[r + d] & DISABLED) == 0
            dist = np.linalg.norm(roll.batch.b["pos"].numpy()[sl, 0:3] - np.asarray(e.state[r + d])[:, 0:3], axis=-1)
            total += float((dist / radius[sl])[ok].sum() / max(int(ok.sum()), 1))
            n += 1
        return total / max(n, 1)

    out = {}
    for d in range(1, steps + 1):
        roll.step()
        if d == horizons[0]:
            out["drop"] = error(0, d)
        if d == horizons[1]:
            out["settled60"] = error(settled_row, d)
        if d == horizons[2]:
            out["settled120"] = error(settled_row, d)
    return out["drop"], out["settled60"], out["settled120"]


# ---------------------------------------------------------------------------------------------- the rest test

def _motion(pos, rot, before_pos, before_rot, inv_mass, inv_inertia, moves, h):
    """PhysicsWorld.motion for every body: (moved / h, the turn x the radius of gyration about the turn / h)."""
    moved = np.linalg.norm(pos - before_pos, axis=-1)
    turn = data_lib._quat_mul(rot, before_rot * np.array([-1, -1, -1, 1], np.float32))[:, 0:3]
    sine = np.linalg.norm(turn, axis=-1)
    big = sine > 1e-9
    k = turn / np.where(big, sine, np.float32(1))[:, None]
    conj = rot * np.array([-1, -1, -1, 1], np.float32)
    local = features._qrot(conj, k)
    w = np.where(moves, (inv_inertia * local * local).sum(-1), np.float32(0))   # turnWeight: k . R diag(inv) R^T k
    safe = np.where(w > 0, w, np.float32(1))
    ratio = np.minimum(np.sqrt(np.maximum(inv_mass, 0) / safe), np.float32(GYRATION))
    turned = np.where(big & (w > 0), 2 * sine * ratio / h, np.float32(0))
    return moved / h, turned.astype(np.float32)


def rest_test(model, normaliser, dataset, worlds_dir, seeds, steps=REST_STEPS, min_asleep=0.75, device=None,
              torch_device="cpu") -> dict:
    """RestTest.swift's restTest on the port: each seed's row T-1 (an episode is left out if fewer than `min_asleep`
    of its enabled bodies are asleep there) with every body's velocity zeroed and sleep cleared, the grab let go, the
    window's u zero, then `steps` network steps in one batch. Returns the result's fields: episodes, skipped,
    bodies, steps, meanSpeed (mm/s), firstSpeed, lateSpeed, fastShare, turningShare, asleep (the share after each
    second), drift (mm) and maxDrift."""
    r = {"episodes": 0, "skipped": 0, "bodies": 0, "steps": steps, "meanSpeed": 0.0, "firstSpeed": 0.0,
         "lateSpeed": 0.0, "fastShare": 0.0, "turningShare": 0.0, "asleep": [], "drift": 0.0, "maxDrift": 0.0}
    per_second = int(round(1 / float(DT)))
    settle, seconds = per_second // 2, steps // per_second
    kept = []
    for s in seeds:
        e = dataset.episode(s)
        flags = np.asarray(e.flags[e.steps - 1])
        enabled = (flags & DISABLED) == 0
        sleeping = int(((flags & ASLEEP) != 0)[enabled].sum())
        if not enabled.any() or sleeping < min_asleep * int(enabled.sum()):
            r["skipped"] += 1
        else:
            kept.append(s)
    r["asleep"] = [0.0] * seconds
    if not kept:
        return r
    batch, stepper, eps = build_batch(dataset, worlds_dir, kept, device)
    rows = [e.steps - 1 for e in eps]
    state, flags, grab, _ = episode_rows(eps, rows)
    state = np.array(state, np.float32)
    state[:, 7:13] = 0
    flags = np.array(flags, np.uint32) & ~np.uint32(ASLEEP)
    grab = np.array(grab, np.float32)
    grab[:, 3] = 0
    n = batch.counts["bodies"]
    roll = Rollout(batch, stepper, model, normaliser, torch_device)
    roll.load(state, flags, grab, np.zeros((3, n, 6), np.float32), np.array(rows))

    world_of = np.repeat(np.arange(len(kept)), batch.host["body_count"])
    sleep = batch.sleep.numpy()[world_of]            # [n,4]: x the sleep speed, y the sleep turn
    en = (flags & DISABLED) == 0
    inv = batch.b["inv"].numpy()[:, 0:3]
    start = state[:, 0:3].copy()
    before_pos, before_rot = state[:, 0:3].copy(), state[:, 3:7].copy()
    h = np.float32(DT)
    speed_sum = first = late = 0.0
    speed_rows = late_rows = awake_rows = fast = turning = 0
    asleep_counts = np.zeros(seconds)
    for s in range(1, steps + 1):
        roll.step()
        pos = batch.b["pos"].numpy()
        rot = batch.b["rot"].numpy()
        info = batch.b["info"].numpy()[:, 1]
        asleep = (info & ASLEEP) != 0
        moves = (pos[:, 3] > 0) & ((info & (ASLEEP | DISABLED)) == 0)
        moved, turned = _motion(pos[:, 0:3], rot, before_pos, before_rot, pos[:, 3], inv, moves, h)
        before_pos, before_rot = pos[:, 0:3].copy(), rot.copy()
        speed = 1000.0 * moved[en].astype(np.float64)
        speed_sum += float(speed.sum())
        speed_rows += int(en.sum())
        if s == 1:
            first += float(speed.sum())
        if s > steps - per_second:
            late += float(speed.sum())
            late_rows += int(en.sum())
        if s > settle:
            awake = en & ~asleep
            awake_rows += int(awake.sum())
            fast += int((awake & (moved > sleep[:, 0])).sum())
            turning += int((awake & (turned > sleep[:, 1])).sum())
        if s % per_second == 0 and s // per_second <= seconds:
            asleep_counts[s // per_second - 1] += float((en & asleep).sum())
    pos = batch.b["pos"].numpy()[:, 0:3]
    d = 1000.0 * np.linalg.norm(pos - start, axis=-1)[en].astype(np.float64)
    count = int(en.sum())
    r["episodes"], r["bodies"] = len(kept), count
    r["meanSpeed"] = speed_sum / max(speed_rows, 1)
    r["firstSpeed"] = first / max(count, 1)
    r["lateSpeed"] = late / max(late_rows, 1)
    r["fastShare"] = fast / max(awake_rows, 1)
    r["turningShare"] = turning / max(awake_rows, 1)
    r["asleep"] = [float(c) / max(count, 1) for c in asleep_counts]
    r["drift"] = float(d.sum()) / max(count, 1)
    r["maxDrift"] = float(d.max()) if len(d) else 0.0
    return r


# ---------------------------------------------------------------------------------------------- both, as the log has them

def validate_all(model, normaliser, dataset, worlds_dir, val_seeds, rest_seeds, device=None, torch_device="cpu",
                 horizons=HORIZONS, rest_steps=REST_STEPS) -> dict:
    """Finetune.swift's `validate` (without the step): the log's keys valDrop10, valRest60, valRest120, restSpeed,
    restTurning, restAsleep, restDrift, restEpisodes, restSkipped. The model is left in eval mode."""
    drop, s60, s120 = drop_and_settled(model, normaliser, dataset, worlds_dir, val_seeds, device, torch_device, horizons)
    rest = rest_test(model, normaliser, dataset, worlds_dir, rest_seeds, rest_steps, device=device,
                     torch_device=torch_device)
    return {"valDrop10": drop, "valRest60": s60, "valRest120": s120, "restSpeed": rest["meanSpeed"],
            "restTurning": rest["turningShare"], "restAsleep": rest["asleep"][-1] if rest["asleep"] else 0.0,
            "restDrift": rest["drift"], "restEpisodes": rest["episodes"], "restSkipped": rest["skipped"]}


def line(step, v, seconds) -> str:
    """Finetune.swift's validation line."""
    return (f"step {step}  val error/radius  drop 10 steps {v['valDrop10']:.4f}  settled 60 steps {v['valRest60']:.4f}  "
            f"120 steps {v['valRest120']:.4f}  rest: speed {v['restSpeed']:.1f} mm/s, turning {100 * v['restTurning']:.1f}%, "
            f"asleep at 2 s {100 * v['restAsleep']:.1f}%, drift {v['restDrift']:.1f} mm  "
            f"({v['restEpisodes']} rest episodes, {v['restSkipped']} skipped; {seconds:.1f} s)")


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--checkpoint", required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--worlds", required=True)
    p.add_argument("--device", default=None, help="the warp device (default: warp's preferred)")
    p.add_argument("--torch-device", default=None)
    p.add_argument("--val-episodes", type=int, default=8)
    p.add_argument("--rest-episodes", type=int, default=24)
    a = p.parse_args(argv)
    wp.config.quiet = True
    device = a.device or str(wp.get_preferred_device())
    torch_device = a.torch_device or ("cuda" if torch.cuda.is_available() else "cpu")
    model, _, normaliser = model_lib.load(Path(a.checkpoint).expanduser())
    model.to(torch_device).eval()
    dataset = data_lib.Dataset(a.data)
    seeds = dataset.seeds("val")
    t0 = time.perf_counter()
    v = validate_all(model, normaliser, dataset, a.worlds, seeds[:a.val_episodes], seeds[:a.rest_episodes], device,
                     torch_device)
    seconds = time.perf_counter() - t0
    print(line(Path(a.checkpoint).stem, v, seconds))
    print(json.dumps({**v, "seconds": seconds}))


if __name__ == "__main__":
    main()
