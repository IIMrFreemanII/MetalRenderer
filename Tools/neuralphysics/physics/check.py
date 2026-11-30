"""The port on a device against the engine's CPU traces, and its throughput.

    python -m physics.check --worlds DIR [--device cuda] [--limit N]          each traced step vs the CPU's
    python -m physics.check --worlds DIR --bench 64,256,1024 [--steps 60]     body-steps a second for batches of piles

The traces are the CPU solver's (NeuralPhysicsTrainer export-worlds --trace 8). On Warp's CPU device the port is
bit-exact; on CUDA the compiler may fuse multiply-adds, so this reports how close it comes (bodies bit-equal, max and
p99 position differences after a step). The bench restarts each world from its traced state at step 0 and steps the
whole batch (worlds repeated to fill it), timing with the device synchronised.
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np
import warp as wp

from . import narrow
from .layout import Batch, World
from .step import Stepper


def check(files, device):
    for f in files:
        w = World.load(f)
        if "trace.before" not in w.t:
            continue
        b = Batch.build([w], device=device)
        stepper = Stepper(b, narrow.narrow_phase)
        line = []
        for t in range(w.t["trace.before"].shape[0]):
            b.set_bodies(w.t["trace.before"][t])
            b.set_grabs(w.t["trace.grab"][t][None])
            stepper.step()
            got, want = b.body_words(), w.t["trace.after"][t]
            d = np.linalg.norm(got.view(np.float32)[:, 0:3] - want.view(np.float32)[:, 0:3], axis=1)
            unequal = int((got != want).any(axis=1).sum())
            flags = int((got[:, 29] != want[:, 29]).sum())
            line.append(f"{unequal}/{len(d)} {d.max() * 1e3:.3f}/{np.percentile(d, 99) * 1e3:.3f} mm f{flags}")
        print(f"{w.name}: " + " | ".join(line), flush=True)


def bench(files, sizes, steps, device):
    worlds = [World.load(f) for f in files]
    worlds = [w for w in worlds if "trace.before" in w.t]
    for size in sizes:
        chosen = [worlds[k % len(worlds)] for k in range(size)]
        t0 = time.time()
        b = Batch.build(chosen, device=device)
        b.set_bodies(np.concatenate([w.t["trace.before"][0] for w in chosen]))
        b.set_grabs(np.stack([w.t["trace.grab"][0] for w in chosen]))
        stepper = Stepper(b, narrow.narrow_phase)
        stepper.step()   # (compiles and warms)
        wp.synchronize_device(device)
        built = time.time() - t0
        t0 = time.time()
        for _ in range(steps):
            stepper.step()
        wp.synchronize_device(device)
        dt = (time.time() - t0) / steps
        n = b.counts["bodies"]
        print(f"{size} worlds, {n} bodies: {dt * 1e3:.1f} ms a step, {n / dt / 1e6:.2f} M body-steps/s "
              f"(build + first step {built:.1f} s)", flush=True)


def floor(files, episodes, device, nudge=1e-4, rows=(1, 10, 60, 300, 600)):
    """The long-run gate: whole episodes on the port, from each world as built, against the engine's recorded ones
    (piles-1's), beside the port against itself with every body moved `nudge` m along x at the start (the chaos
    floor: how far two runs that differ by a nudge drift apart). Per row, the median and the 99th percentile over
    bodies of the position difference. The port is within the floor when its gap to the CPU is no bigger."""
    from . import commands
    worlds = [World.load(f) for f in files]
    worlds = [w for w in worlds if (Path(episodes) / f"{w.meta.get('seed')}.safetensors").exists()]
    if not worlds:
        print("no worlds with recorded episodes")
        return
    from safetensors.numpy import load_file
    want = np.concatenate([load_file(str(Path(episodes) / f"{w.meta['seed']}.safetensors"))["state"]
                           for w in worlds], axis=1)
    T = min(want.shape[0] - 1, max(rows))
    runs = []
    for k, shift in enumerate([0.0, nudge]):
        b = Batch.build(worlds, device=device)
        if shift:
            words = b.body_words()
            fl = words.view(np.float32)
            fl[:, 0] += np.float32(shift)
            fl[:, 16] += np.float32(shift)   # (its prevPosition too: the start pose)
            b.set_bodies(words)
        state, _, _, sec = commands.rollout(b, Stepper(b, narrow.narrow_phase), T)
        runs.append(state)
        print(f"run {k} ({'nudged' if shift else 'as built'}): {len(worlds)} worlds, {b.counts['bodies']} bodies, "
              f"{sec * 1e3:.1f} ms a step", flush=True)
    for r in rows:
        if r > T:
            continue
        cpu = np.linalg.norm(runs[0][r, :, 0:3] - want[r, :, 0:3], axis=1)
        own = np.linalg.norm(runs[0][r, :, 0:3] - runs[1][r, :, 0:3], axis=1)
        exact = np.mean(np.all(runs[0][r] == want[r], axis=1))
        print(f"row {r}: port vs CPU median {np.median(cpu) * 1e3:.4f} p99 {np.percentile(cpu, 99) * 1e3:.3f} mm "
              f"({exact:.1%} of bodies bit-equal) | nudged port vs port median {np.median(own) * 1e3:.4f} "
              f"p99 {np.percentile(own, 99) * 1e3:.3f} mm", flush=True)


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--worlds", required=True)
    p.add_argument("--device", default=None)
    p.add_argument("--limit", type=int, default=0)
    p.add_argument("--bench", default="")
    p.add_argument("--steps", type=int, default=60)
    p.add_argument("--floor", default="", help="a dataset's episodes folder: whole episodes vs the recorded ones and the nudge floor")
    a = p.parse_args(argv)
    wp.config.quiet = True
    device = a.device or str(wp.get_preferred_device())
    files = sorted(Path(a.worlds).expanduser().glob("*.safetensors"))
    if a.limit:
        files = files[:a.limit]
    print(f"device {device}, {len(files)} worlds files", flush=True)
    if a.floor:
        floor(files, Path(a.floor).expanduser(), device)
    elif a.bench:
        bench(files, [int(x) for x in a.bench.split(",")], a.steps, device)
    else:
        check(files, device)


if __name__ == "__main__":
    main()
