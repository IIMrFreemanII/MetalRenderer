"""The explosion suite (.claude/plans/neural-p2.md): a network's rollouts against the port's own solver, on piles of six
sets, a shard (a list of piles of one set) at a time.

    python suite.py --weights W --sets usual,far --worlds ~/MetalRendererNeuralPhysics/worlds \
        --data ~/MetalRendererNeuralPhysics/datasets/piles-1 --out DIR [--nudges K] [--shard-piles N] [--limit N]
        [--steps N] [--batch-bodies N] [--device D] [--torch-device T] [--rest]

Each shard writes `<out>/<set>/<shard>.json`; `report.py <out>` merges them. On Modal one container runs a shard
(`modal_app.py::suite`).

The rules are the Mac's (ExplosionCheck.swift, Evaluate.swift), against the port's truth instead of recorded episodes:
- the truth of a pile is the solver on the port from row 0 (`Rollout.fresh` + `solver_step`); per row a kernel writes
  each body's break flags (bit 0 over the top speed, bit 1 outside the arena, bit 2 disabled) into a device uint8
  [rows, bodies]; a pile whose truth has a body that breaks has a "port break" (the floor: no comparison);
- the network's K rollouts of a pile (rollout 0 as the truth's row `start`, the others nudged 0.1 mm), device graphs;
  per row a kernel marks a world exploded where a body breaks and the truth's does not, or where it counted a failure;
- errors at the horizons (position / radius, rotation in degrees) over bodies enabled in the truth's row, rollout 0;
  the chaos floor (usual, far): the truth again with every body nudged 0.1 mm, against the truth.
Only the horizons' poses, the per-world marks and the timing are read back; no Python loop runs over bodies or pairs.

The planning half (`SETS`, `piles`, `shards`, `plan_shard_piles`) needs only the standard library, so Modal's local
entrypoint (which has no numpy, torch or warp) can import this file; the rest is defined where those are installed.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
import tempfile
import time
from collections import namedtuple
from pathlib import Path

try:
    import numpy as np
    import torch
    import warp as wp
    HEAVY = True
except ImportError:   # (Modal's local environment: planning only)
    HEAVY = False

# ---------------------------------------------------------------------------------------------- the sets

SetSpec = namedtuple("SetSpec", "start steps horizons nudges source")
HORIZONS = (1, 10, 60, 300, 600)
SETS = {
    "usual": SetSpec(0, 600, HORIZONS, 4, "dataset test, not far"),
    "far": SetSpec(0, 600, HORIZONS, 4, "dataset far, all splits"),
    "mixed": SetSpec(0, 600, HORIZONS, 1, "suite files"),
    "heldOut": SetSpec(0, 600, HORIZONS, 1, "suite files"),
    "big": SetSpec(0, 600, HORIZONS, 1, "suite files"),
    "blasts": SetSpec(240, 360, (1, 10, 60, 120, 360), 1, "suite files"),
}
SET_ORDER = tuple(SETS)
SUITE_SEEDS = {"mixed": (400000, 402000), "heldOut": (402000, 402400), "big": (403000, 403500),
               "blasts": (404000, 404200)}   # [first, end)
CHAOS_SETS = ("usual", "far")
MEAN_BODIES = {"mixed": 300, "heldOut": 300, "big": 4096, "blasts": 100}   # (for the plan's estimate, suite sets)
KINDS = 10                      # box, sphere, cylinder, capsule, cone, torus, cell, volume, held-out cell, held-out volume
NUDGE = 1.0e-4                  # m
CHAOS_K = 1000                  # the chaos floor's nudge seed
FAR_ROW = 1 << 30
BATCH_BODIES = 150_000
TOP_SPEED, ARENA, ARENA_PAD = 30.0, 60.0, 30.0
TRUTH_RATE, NETWORK_RATE = 1.7e6, 1.0e6   # body-steps a second on an L4 (the estimate's)


def piles(set_name, worlds_root, data_root, check=True):
    """[(seed, world file path)] of a set. usual: the dataset's test piles that aren't far; far: its far piles, every
    split; the suite sets: their seed range, `<worlds_root>/suite/<set>-<seed>.safetensors`. A dataset pile's file is
    `<worlds_root>/piles-1-<seed>.safetensors` if it exists, else `<worlds_root>/piles-1/piles-1-<seed>.safetensors`
    (`check` False: that nested one, without looking: the Volume's layout, from a machine that doesn't have it)."""
    root = Path(worlds_root).expanduser()
    if set_name in SUITE_SEEDS:
        lo, hi = SUITE_SEEDS[set_name]
        return [(s, str(root / "suite" / f"{set_name}-{s}.safetensors")) for s in range(lo, hi)]
    if set_name not in ("usual", "far"):
        raise ValueError(f"unknown set {set_name!r}")
    data = Path(data_root).expanduser()
    index = json.loads((data / "index.json").read_text())
    if set_name == "usual":
        seeds = [e["seed"] for e in index["episodes"] if e["split"] == "test" and not e["far"]]
    else:
        seeds = [e["seed"] for e in index["episodes"] if e["far"]]
    name = data.name
    out = []
    for s in seeds:
        flat = root / f"{name}-{s}.safetensors"
        out.append((s, str(flat if check and flat.exists() else root / name / f"{name}-{s}.safetensors")))
    return out


def shards(set_name, piles_, shard_piles=0, nudges=None, steps=None, **extra):
    """The shard specs of a set's piles, `shard_piles` to a shard (0: one shard): {set, shard, seeds, worlds, nudges,
    start, steps, horizons} and `extra` (weights, out, ...). `steps` shortens a run (horizons past it dropped)."""
    st = SETS[set_name]
    steps = steps or st.steps
    horizons = [h for h in st.horizons if h <= steps] or [steps]
    per = shard_piles if shard_piles and shard_piles > 0 else max(len(piles_), 1)
    out = []
    for i, lo in enumerate(range(0, len(piles_), per)):
        chunk = piles_[lo:lo + per]
        out.append({"set": set_name, "shard": f"{set_name}-{i:03d}", "seeds": [int(s) for s, _ in chunk],
                    "worlds": [str(p) for _, p in chunk], "nudges": int(nudges or st.nudges), "start": st.start,
                    "steps": int(steps), "horizons": horizons, **extra})
    return out


def body_steps(set_name, n_piles, mean_bodies, nudges=None, steps=None):
    """(truth body-steps, network body-steps) of a set: the truth runs from row 0 to start + steps (twice for the chaos
    floor), the network K rollouts of `steps` steps."""
    st = SETS[set_name]
    steps = steps or st.steps
    k = nudges or st.nudges
    truth = n_piles * mean_bodies * (st.start + steps) * (2 if set_name in CHAOS_SETS else 1)
    return truth, n_piles * mean_bodies * k * steps


def plan_shard_piles(set_name, n_piles, mean_bodies, nudges=None, steps=None, target_s=600, most=16):
    """Piles to a shard so that a shard is about `target_s` seconds of work at the L4's rates and a set has at most
    `most` shards."""
    t, n = body_steps(set_name, n_piles, mean_bodies, nudges, steps)
    seconds = t / TRUTH_RATE + n / NETWORK_RATE
    count = min(most, max(1, math.ceil(seconds / target_s)), max(n_piles, 1))
    return max(1, math.ceil(n_piles / count))


def result_path(spec) -> Path:
    """Where a shard's JSON goes: `<out>/<set>/<shard>.json` (the rest test's: `<out>/rest.json`)."""
    out = Path(spec["out"]).expanduser()
    return out / "rest.json" if spec["set"] == "rest" else out / spec["set"] / f"{spec['shard']}.json"


def write_result(spec, result) -> Path:
    path = result_path(spec)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(result))
    return path


if HEAVY:
    import data as data_lib
    import model as model_lib
    from physics import broad, colour, commands, narrow, rollout, solve
    from physics.layout import Batch, World
    from physics.rollout import Rollout
    from physics.step import Stepper
    from physics.wmath import MODULE_OPTIONS, DISABLED

    wp.set_module_options(MODULE_OPTIONS)

    # ------------------------------------------------------------------------------------------ kernels

    @wp.kernel
    def truth_flags_kernel(pos: wp.array(dtype=wp.vec4), info: wp.array(dtype=wp.vec4ui),
                           u: wp.array3d(dtype=float), world_of: wp.array(dtype=wp.int32),
                           arena: wp.array(dtype=float), top: wp.array(dtype=float), row: int,
                           flags: wp.array2d(dtype=wp.uint8), first: wp.array(dtype=wp.int32)):
        """The truth's bodies at `row`: bit 0 faster than the world's top speed (the step velocity of the window), bit 1
        outside the arena box, bit 2 disabled (a disabled body breaks nothing). The world's first breaking row."""
        i = wp.tid()
        bits = int(0)
        f = info[i]
        if (f[1] & DISABLED) != wp.uint32(0):
            bits = 4
        else:
            w = world_of[i]
            speed = wp.sqrt(u[2, i, 0] * u[2, i, 0] + u[2, i, 1] * u[2, i, 1] + u[2, i, 2] * u[2, i, 2])
            if not (speed <= top[w]):
                bits = bits | 1
            p = pos[i]
            a = arena[w]
            if not (wp.abs(p[0]) < a and wp.abs(p[2]) < a and p[1] > -5.0 and p[1] < 60.0):
                bits = bits | 2
            if bits != 0:
                wp.atomic_min(first, w, row)
        flags[row, i] = wp.uint8(bits)

    @wp.kernel
    def explode_kernel(pos: wp.array(dtype=wp.vec4), u: wp.array3d(dtype=float), world_of: wp.array(dtype=wp.int32),
                       tmap: wp.array(dtype=wp.int32), kind: wp.array(dtype=wp.int32), arena: wp.array(dtype=float),
                       top: wp.array(dtype=float), flags: wp.array2d(dtype=wp.uint8),
                       failures: wp.array(dtype=wp.int32), row: int, first: wp.array(dtype=wp.int32),
                       kinds_broken: wp.array(dtype=wp.int32)):
        """The network's bodies at `row` against the truth's flags: a world explodes at the first row where a body of
        it is over the top speed while the truth's isn't, or outside while the truth's isn't (bodies the truth has
        disabled skipped), or where it has counted a failure. `kinds_broken`: the kinds of the bodies that broke in
        that first row."""
        i = wp.tid()
        w = world_of[i]
        if first[w] < row:
            return
        if failures[w] > 0:
            wp.atomic_min(first, w, row)
        fl = int(flags[row, tmap[i]])
        if (fl & 4) != 0:
            return
        speed = wp.sqrt(u[2, i, 0] * u[2, i, 0] + u[2, i, 1] * u[2, i, 1] + u[2, i, 2] * u[2, i, 2])
        bad = False
        if not (speed <= top[w]) and (fl & 1) == 0:
            bad = True
        p = pos[i]
        a = arena[w]
        if not (wp.abs(p[0]) < a and wp.abs(p[2]) < a and p[1] > -5.0 and p[1] < 60.0) and (fl & 2) == 0:
            bad = True
        if bad:
            wp.atomic_min(first, w, row)
            wp.atomic_or(kinds_broken, w, 1 << kind[i])

    # ------------------------------------------------------------------------------------------ host helpers

    def nudge_directions(seed, k, n):
        """[n,3] float32: each a seeded random unit direction times 0.1 mm (the Mac's: components uniform in [-1,1],
        redrawn while the squared length is under 1e-4)."""
        rng = np.random.default_rng((int(seed) * 0x9E3779B97F4A7C15 + int(k)) % (1 << 64))
        d = rng.uniform(-1, 1, (n, 3))
        while True:
            bad = (d * d).sum(1) < 1e-4
            if not bad.any():
                break
            d[bad] = rng.uniform(-1, 1, (int(bad.sum()), 3))
        d /= np.linalg.norm(d, axis=1, keepdims=True)
        return (d * NUDGE).astype(np.float32)

    def rotation_error_deg(q, qt):
        """2 atan2(|vec(qt conj(q))|, |w|) in degrees, per row (float64)."""
        q = np.asarray(q, np.float64)
        qt = np.asarray(qt, np.float64)
        d = data_lib._quat_mul(qt, q * np.array([-1, -1, -1, 1], np.float64))
        return np.degrees(2 * np.arctan2(np.linalg.norm(d[:, :3], axis=1), np.abs(d[:, 3])))

    def per_world_mean(values, enabled, world, count):
        """(mean per world over enabled rows, NaN where none)."""
        s = np.bincount(world, weights=np.where(enabled, values, 0.0), minlength=count)
        c = np.bincount(world, weights=enabled.astype(np.float64), minlength=count)
        with np.errstate(invalid="ignore", divide="ignore"):
            return np.where(c > 0, s / np.maximum(c, 1), np.nan)

    def _num(a):
        return [None if not math.isfinite(v) else float(v) for v in np.asarray(a, np.float64).tolist()]

    def _body_count(path):
        from safetensors import safe_open
        with safe_open(str(path), framework="np") as f:
            return int(f.metadata()["bodies"])

    def _top_speed(world):
        try:
            return float(json.loads(world.meta["constants"])["topSpeed"])
        except (KeyError, ValueError):
            return TOP_SPEED

    def _batches(counts, k, chaos, cap):
        """Consecutive piles in groups of at most `cap` bodies (counting the larger of the truth's batch and the
        network's: bodies x max(K, 2 for the chaos copy)), at least one pile each."""
        weight = max(k, 2 if chaos else 1)
        out, cur, size = [], [], 0
        for i, c in enumerate(counts):
            if cur and size + c * weight > cap:
                out.append(cur)
                cur, size = [], 0
            cur.append(i)
            size += c * weight
        if cur:
            out.append(cur)
        return out

    def _sync(device, torch_device):
        wp.synchronize_device(device)
        if torch.device(torch_device).type == "cuda":
            torch.cuda.synchronize(torch.device(torch_device))

    def _warm(device):
        """Every kernel module compiled before anything is timed."""
        for m in (broad, narrow, colour, solve, commands, rollout, sys.modules[__name__]):
            wp.load_module(m, device=device)

    # ------------------------------------------------------------------------------------------ one shard

    def run_shard(spec, device=None, torch_device=None, plant=None, plant_truth=None) -> dict:
        """One shard (spec: set, shard, seeds, worlds, nudges, start, steps, horizons, weights) -> the result dict.

        Test hooks (small, for tests/test_suite.py only):
          plant=(network_world, body_local, row)       before the network's step that makes `row`, the body's window
              velocity set to 100 m/s up (the network moves a body by its window's velocity plus its output); the
              network world is the shard's pile index x K + rollout.
          plant_truth=(pile, body_local, row)          after the solver's step that makes `row`, the body's window
              velocity set to 100 m/s up (the truth's own break at that row, in the truth only; the solver itself
              clamps a body's speed to the top speed, so only a kick could do it).
        """
        t_build = time.perf_counter()
        device = str(device or wp.get_preferred_device())
        torch_device = str(torch_device or wp.device_to_torch(device))
        set_name, start, steps = spec["set"], int(spec["start"]), int(spec["steps"])
        horizons = [int(h) for h in spec["horizons"]]
        H = len(horizons)
        K = int(spec["nudges"])
        chaos = set_name in CHAOS_SETS
        cap = int(spec.get("batch_bodies") or BATCH_BODIES)
        _warm(device)
        model, _, normaliser = model_lib.load(Path(spec["weights"]).expanduser())
        model.to(torch_device).eval()
        paths = list(spec["worlds"])
        seeds = [int(s) for s in spec["seeds"]]
        counts = [_body_count(p) for p in paths]
        gpu = torch.cuda.get_device_name(torch.device(torch_device)) if torch.device(torch_device).type == "cuda" else None

        piles_out = [None] * len(paths)
        rollouts_out = []
        kind_sums = np.zeros((H, 3, KINDS))   # per horizon: position error sum, rotation error sum, body count
        timing = {"build_s": 0.0, "truth_s": 0.0, "network_s": 0.0, "truth_body_steps": 0, "network_body_steps": 0}
        timing["build_s"] += time.perf_counter() - t_build

        for group in _batches(counts, K, chaos, cap):
            p0, p1 = group[0], group[-1] + 1
            t0 = time.perf_counter()
            worlds = [World.load(paths[i]) for i in group]
            W = len(worlds)
            wset = worlds + (worlds if chaos else [])
            tb = Batch.build(wset, device=device)
            stepper = Stepper(tb, narrow.narrow_phase)
            tbf, tbc = tb.host["body_first"], tb.host["body_count"]
            n_main = int(tbc[:W].sum())
            kinds_main = np.concatenate([w.t["kinds"].reshape(-1).astype(np.int32) if "kinds" in w.t
                                         else np.zeros(int(c), np.int32) for w, c in zip(worlds, tbc[:W])])
            kinds_main = np.clip(kinds_main, 0, KINDS - 1)
            radius = np.maximum(tb.constants[:n_main, 12].astype(np.float64), 1e-6)
            top_p = np.array([_top_speed(w) for w in worlds], np.float32)
            world_main = np.repeat(np.arange(W), tbc[:W])
            if chaos:   # the second copy of every world: each enabled body nudged, its previous pose the nudged one
                words = tb.body_words()
                fl = words.view(np.float32)
                for j in range(W):
                    sl = slice(int(tbf[W + j]), int(tbf[W + j] + tbc[W + j]))
                    on = ((words[sl, 29] & 4) == 0)[:, None]
                    fl[sl, 0:3] += nudge_directions(seeds[group[j]], CHAOS_K, int(tbc[W + j])) * on
                    fl[sl, 16:19] = fl[sl, 0:3]
                tb.set_bodies(words)
            roll = Rollout.fresh(tb, stepper)
            # (the arena: 60 m, or the world's start footprint + 30 m where that is bigger)
            pos0 = tb.b["pos"].numpy()[:n_main]
            reach = np.zeros(W, np.float32)
            np.maximum.at(reach, world_main, np.maximum(np.abs(pos0[:, 0]), np.abs(pos0[:, 2])))
            arena_p = np.maximum(np.float32(ARENA), reach + np.float32(ARENA_PAD)).astype(np.float32)
            total = start + steps
            flags = wp.zeros((total + 1, max(n_main, 1)), dtype=wp.uint8, device=device)
            port_first = wp.array(np.full(max(W, 1), FAR_ROW, np.int32), dtype=wp.int32, device=device)
            arena_t = wp.array(arena_p, dtype=float, device=device)
            top_t = wp.array(top_p, dtype=float, device=device)
            snap = {}

            def snapshot():
                gt = tb.grab_target.numpy()[:W]
                ga = tb.grab_anchor.numpy()[:W]
                gb = tb.grab_body.numpy()[:W]
                g = np.zeros((W, 12), np.uint32)
                g[:, 0:4] = gt.view(np.uint32)
                g[:, 4:8] = ga.view(np.uint32)
                g[:, 8] = gb
                snap["words"] = tb.body_words()[:n_main]
                snap["grab"] = g
                snap["u"] = roll.window_u.numpy()[:, :n_main].copy()

            tpos, trot, tdis = {}, {}, {}
            at_rows = {start + h: i for i, h in enumerate(horizons)}
            timing["build_s"] += time.perf_counter() - t0

            # ---- the truth
            _sync(device, torch_device)
            t0 = time.perf_counter()
            if start == 0:
                snapshot()
            for row in range(1, total + 1):
                roll.solver_step()
                if plant_truth is not None and plant_truth[2] == row and p0 <= plant_truth[0] < p1:
                    uu = roll.window_u.numpy()
                    uu[2, int(tbf[plant_truth[0] - p0]) + int(plant_truth[1]), 1] = 100.0
                    roll.window_u.assign(uu)
                wp.launch(truth_flags_kernel, dim=n_main, device=device,
                          inputs=[tb.b["pos"], tb.b["info"], roll.window_u, tb.world_of_body, arena_t, top_t, row, flags,
                                  port_first])
                if row == start and start > 0:
                    snapshot()
                if row in at_rows:
                    _sync(device, torch_device)
                    h = at_rows[row]
                    tpos[h] = tb.b["pos"].numpy()[:, 0:3].copy()
                    trot[h] = tb.b["rot"].numpy().copy()
                    tdis[h] = (tb.b["info"].numpy()[:n_main, 1] & 4) != 0
            _sync(device, torch_device)
            timing["truth_s"] += time.perf_counter() - t0
            timing["truth_body_steps"] += int(tb.counts["bodies"]) * total
            port_first_h = port_first.numpy()[:W].copy()
            del roll, stepper, tb

            # ---- the network: every pile K times (world j * K + k)
            t0 = time.perf_counter()
            net_worlds = [w for w in worlds for _ in range(K)]
            nb = Batch.build(net_worlds, device=device)
            nbf, nbc = nb.host["body_first"], nb.host["body_count"]
            n_net, WK = int(nb.counts["bodies"]), W * K
            tbf_main = np.concatenate([[0], np.cumsum(tbc[:W])[:-1]]).astype(np.int64)
            pile_of_world = np.arange(WK) // K
            world_net = np.repeat(np.arange(WK), nbc)
            tmap = (np.repeat(tbf_main[pile_of_world], nbc) + (np.arange(n_net) - np.repeat(nbf, nbc))).astype(np.int64)
            words = snap["words"][tmap].copy()
            fl = words.view(np.float32)
            enabled0 = ((words[:, 29] & 4) == 0)[:, None]
            for w in range(WK):
                k = w % K
                if k > 0:
                    sl = slice(int(nbf[w]), int(nbf[w] + nbc[w]))
                    fl[sl, 0:3] += nudge_directions(seeds[group[w // K]], k, int(nbc[w])) * enabled0[sl]
            nb.set_bodies(words)
            nb.set_grabs(snap["grab"][pile_of_world])
            net_roll = Rollout(nb, Stepper(nb, narrow.narrow_phase), model, normaliser, torch_device,
                               device_graphs=True)
            u = np.zeros((3, max(n_net, 1), 6), np.float32)
            u[:, :n_net] = snap["u"][:, tmap]
            net_roll.window_u.assign(u)
            net_roll.rows[:] = start
            tmap_t = wp.array(tmap.astype(np.int32), dtype=wp.int32, device=device)
            kind_t = wp.array(kinds_main[tmap].astype(np.int32), dtype=wp.int32, device=device)
            arena_n = wp.array(np.repeat(arena_p, K), dtype=float, device=device)
            top_n = wp.array(np.repeat(top_p, K), dtype=float, device=device)
            first_row = wp.array(np.full(WK, FAR_ROW, np.int32), dtype=wp.int32, device=device)
            kinds_broken = wp.zeros(WK, dtype=wp.int32, device=device)
            first_body = nbf
            sel0 = np.nonzero(world_net % K == 0)[0]            # rollout 0's bodies
            pile0 = world_net[sel0] // K
            err = {}
            timing["build_s"] += time.perf_counter() - t0

            _sync(device, torch_device)
            t0 = time.perf_counter()
            for t in range(1, steps + 1):
                row = start + t
                if plant is not None and plant[2] == row and p0 * K <= plant[0] < p1 * K:
                    uu = net_roll.window_u.numpy()
                    uu[2, int(first_body[plant[0] - p0 * K]) + int(plant[1]), 1] = 100.0
                    net_roll.window_u.assign(uu)
                net_roll.step()
                wp.launch(explode_kernel, dim=n_net, device=device,
                          inputs=[nb.b["pos"], net_roll.window_u, nb.world_of_body, tmap_t, kind_t, arena_n, top_n,
                                  flags, net_roll._failures, row, first_row, kinds_broken])
                if t in horizons:
                    _sync(device, torch_device)
                    h = horizons.index(t)
                    pos = nb.b["pos"].numpy()[sel0, 0:3].astype(np.float64)
                    rot = nb.b["rot"].numpy()[sel0]
                    tm = tmap[sel0]
                    ok = ~tdis[h][tm]
                    d = np.linalg.norm(pos - tpos[h][tm], axis=1) / radius[tm]
                    a = rotation_error_deg(rot, trot[h][tm])
                    err[h] = (per_world_mean(d, ok, pile0, W), per_world_mean(a, ok, pile0, W))
                    on = ok & np.isfinite(d) & np.isfinite(a)
                    kk = kinds_main[tm]
                    kind_sums[h, 0] += np.bincount(kk[on], weights=d[on], minlength=KINDS)
                    kind_sums[h, 1] += np.bincount(kk[on], weights=a[on], minlength=KINDS)
                    kind_sums[h, 2] += np.bincount(kk[on], minlength=KINDS)
            _sync(device, torch_device)
            timing["network_s"] += time.perf_counter() - t0
            timing["network_body_steps"] += n_net * steps
            first = first_row.numpy()[:WK].copy()
            broken = kinds_broken.numpy()[:WK].copy()
            del net_roll, nb

            # ---- the chaos floor: the nudged truth against the truth, over the bodies enabled in the truth's row
            chaos_err = {}
            if chaos:
                for h in range(H):
                    ok = ~tdis[h]
                    d = np.linalg.norm(tpos[h][n_main:].astype(np.float64) - tpos[h][:n_main], axis=1) / radius
                    a = rotation_error_deg(trot[h][n_main:], trot[h][:n_main])
                    chaos_err[h] = (per_world_mean(d, ok, world_main, W), per_world_mean(a, ok, world_main, W))

            for j in range(W):
                rec = {"seed": seeds[group[j]], "bodies": int(tbc[j]), "port_breaks": bool(port_first_h[j] < FAR_ROW),
                       "port_first_row": int(port_first_h[j]) if port_first_h[j] < FAR_ROW else None,
                       "pos": _num([err[h][0][j] for h in range(H)]), "rot": _num([err[h][1][j] for h in range(H)])}
                if chaos:
                    rec["chaos_pos"] = _num([chaos_err[h][0][j] for h in range(H)])
                    rec["chaos_rot"] = _num([chaos_err[h][1][j] for h in range(H)])
                piles_out[group[j]] = rec
                for k in range(K):
                    w = j * K + k
                    rollouts_out.append({"pile": group[j], "seed": seeds[group[j]], "k": k,
                                         "exploded_row": int(first[w]) if first[w] < FAR_ROW else None,
                                         "kinds_broken": int(broken[w])})

        return {"set": set_name, "shard": spec.get("shard"), "weights": str(spec["weights"]), "device": device,
                "gpu": gpu, "start": start, "steps": steps, "horizons": horizons, "nudges": K,
                "piles": piles_out, "rollouts": rollouts_out,
                "kinds": {"pos": kind_sums[:, 0].tolist(), "rot": kind_sums[:, 1].tolist(),
                          "count": kind_sums[:, 2].tolist()},
                "timing": timing}

    # ------------------------------------------------------------------------------------------ the rest test

    def run_rest(spec, device=None, torch_device=None) -> dict:
        """validate.rest_test on the dataset's test piles (spec: weights, data, worlds)."""
        import validate
        t0 = time.perf_counter()
        device = str(device or wp.get_preferred_device())
        torch_device = str(torch_device or wp.device_to_torch(device))
        model, _, normaliser = model_lib.load(Path(spec["weights"]).expanduser())
        model.to(torch_device).eval()
        dataset = data_lib.Dataset(spec["data"])
        # (The test piles' worlds are at the worlds folder's top; train/val ones in piles-1/.)
        root = Path(spec["worlds"]).expanduser()
        seeds = dataset.seeds("test", far=False)
        worlds_dir = root if validate.world_path(dataset, root, seeds[0]).exists() else root / dataset.root.name
        r = validate.rest_test(model, normaliser, dataset, worlds_dir, seeds, device=device,
                               torch_device=torch_device)
        return {"set": "rest", "weights": str(spec["weights"]), "device": device, "result": r,
                "seconds": time.perf_counter() - t0}

    def run(spec, **kw) -> dict:
        """A shard, or the rest test (set "rest")."""
        return run_rest(spec, **kw) if spec["set"] == "rest" else run_shard(spec, **kw)

    # ------------------------------------------------------------------------------------------ command line

    def main(argv=None):
        p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
        p.add_argument("--weights", required=True)
        p.add_argument("--sets", default="usual,far")
        p.add_argument("--worlds", required=True, help="the worlds folder (piles-1/ and suite/ in it)")
        p.add_argument("--data", required=True, help="the dataset folder (index.json)")
        p.add_argument("--nudges", type=int, default=0, help="rollouts a pile (default: the set's)")
        p.add_argument("--shard-piles", type=int, default=0)
        p.add_argument("--limit", type=int, default=0, help="piles per set (local tries)")
        p.add_argument("--steps", type=int, default=0, help="steps instead of the set's (local tries)")
        p.add_argument("--batch-bodies", type=int, default=BATCH_BODIES)
        p.add_argument("--out", default=str(Path(tempfile.gettempdir()) / "neural-suite"))
        p.add_argument("--device", default=None)
        p.add_argument("--torch-device", default=None)
        p.add_argument("--rest", action="store_true", help="also the rest test on the dataset's test piles")
        a = p.parse_args(argv)
        wp.config.quiet = True
        extra = {"weights": a.weights, "out": a.out, "batch_bodies": a.batch_bodies}
        specs = []
        for name in [s for s in a.sets.split(",") if s]:
            ps = piles(name, a.worlds, a.data)
            if a.limit:
                ps = ps[:a.limit]
            specs += shards(name, ps, a.shard_piles, a.nudges or None, a.steps or None, **extra)
        if a.rest:
            specs.append({"set": "rest", "weights": a.weights, "data": a.data, "worlds": a.worlds, "out": a.out})
        for spec in specs:
            t0 = time.perf_counter()
            result = run(spec, device=a.device, torch_device=a.torch_device)
            path = write_result(spec, result)
            print(f"{spec['set']} {spec.get('shard', '')}: {time.perf_counter() - t0:.1f} s -> {path}", flush=True)


if __name__ == "__main__":
    if not HEAVY:
        raise SystemExit("suite.py needs numpy, torch and warp (~/.venvs/neuralrender)")
    main()
