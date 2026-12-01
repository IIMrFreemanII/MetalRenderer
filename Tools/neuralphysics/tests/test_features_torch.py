"""features_torch.assemble (the graph built on the torch device) against features.assemble, on synthetic data and on the
port's rollout state, and a network rollout with device graphs against the host's."""
import time
from pathlib import Path

import numpy as np
import pytest
import torch

import features
import features_torch
from conftest import need

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
EXACT = ("senders", "receivers", "incoming_starts", "incoming", "incoming_table", "moving", "radii", "graph_of_node",
         "node_starts")


def _compare(a, b, tol=1e-6):
    for k in ("nodes", "edges", "targets"):
        x, y = getattr(a, k), getattr(b, k)
        assert x.shape == y.shape, k
        assert x.dtype == torch.float32 and y.dtype == torch.float32, k
        if x.numel():
            assert float((x - y).abs().max()) <= tol, k
    for k in EXACT:
        x, y = getattr(a, k), getattr(b, k)
        assert x.dtype == y.dtype and torch.equal(x, y), k


def _synthetic(rng, sizes=(120, 90, 150), pairs=700):
    starts = np.concatenate([[0], np.cumsum(sizes)])
    N = int(starts[-1])
    f = lambda *s: rng.standard_normal(s).astype(np.float32)
    quat = f(N, 4)
    quat /= np.linalg.norm(quat, axis=1, keepdims=True)
    const = np.abs(f(N, 16)) + 0.05
    flags = rng.choice([0, 0, 0, 1, 2, 4, 5, 3], N).astype(np.uint32)
    held = np.zeros(N, bool)
    held[[3, 200]] = True
    flags[3], flags[200] = 1, 4   # one held asleep, one held disabled
    gid = np.repeat(np.arange(len(sizes)), sizes).astype(np.int64)
    owner = np.sort(rng.integers(0, len(sizes), pairs))
    a = starts[owner] + (rng.random(pairs) * np.take(sizes, owner)).astype(np.int64)
    b = starts[owner] + (rng.random(pairs) * np.take(sizes, owner)).astype(np.int64)
    b = np.where(rng.random(pairs) < 0.3, -1 - rng.integers(0, 5, pairs), b)
    return {"pos": f(N, 3), "quat": quat, "hist": f(N, 18), "flags": flags, "target": f(N, 6), "held": held,
            "const": const, "grabpull": f(N, 7), "gid": gid, "pair_a": a, "pair_b": b, "pair_data": f(pairs, 11)}, starts


def _normaliser(rng):
    return {f"{g}{m}": (rng.random(n).astype(np.float32) + (0.5 if m == "Std" else 0)).tolist()
            for g, n in (("node", 41), ("edge", 19), ("target", 6)) for m in ("Mean", "Std")}


@pytest.mark.parametrize("scaled", [False, True])
@pytest.mark.parametrize("seed", [0, 1])
def test_synthetic_equals_host(scaled, seed):
    rng = np.random.default_rng(seed)
    cat, starts = _synthetic(rng)
    scale = _normaliser(rng) if scaled else None
    want = features.assemble(cat, [int(x) for x in starts], scale)
    tcat = {k: torch.from_numpy(np.ascontiguousarray(v)) for k, v in cat.items()}
    tcat["flags"] = tcat["flags"].to(torch.int32)
    got = features_torch.assemble(tcat, torch.from_numpy(starts), scale)
    _compare(got, want)
    sc = features_torch.Scale(scale, "cpu") if scaled else None
    _compare(features_torch.assemble(tcat, [int(x) for x in starts], sc), want)
    assert 700 < got.edges.shape[0] < 1400   # body pairs (two edges) and static pairs (one) both present


def test_no_pairs():
    rng = np.random.default_rng(3)
    cat, starts = _synthetic(rng, pairs=0)
    want = features.assemble(cat, [int(x) for x in starts])
    got = features_torch.assemble({k: torch.from_numpy(np.ascontiguousarray(v)) for k, v in cat.items()}, starts)
    _compare(got, want)


def _two_worlds():
    pytest.importorskip("warp")
    import warp
    warp.config.quiet = True
    from physics import narrow
    from physics.layout import Batch, World
    from physics.step import Stepper
    paths = [WORLDS / "classic-269.safetensors", WORLDS / "piles-1-239.safetensors"]
    need(*paths)
    batch = Batch.build([World.load(p) for p in paths], device="cpu")
    return batch, Stepper(batch, narrow.narrow_phase)


def test_rollout_graphs_equal_host():
    from physics.rollout import Rollout
    batch, stepper = _two_worlds()
    roll = Rollout.fresh(batch, stepper, device_graphs=True)
    for _ in range(30):
        roll.solver_step()
    c = roll.begin()
    assert c.count > 0
    for scale in (None, _normaliser(np.random.default_rng(5))):
        roll.device_graphs = False
        t0 = time.perf_counter()
        host = roll.graphs(c, scale)
        t_host = time.perf_counter() - t0
        roll.device_graphs = True
        roll.graphs(c, scale)
        t0 = time.perf_counter()
        dev = roll.graphs(c, scale)
        t_dev = time.perf_counter() - t0
        _compare(dev, host)
        print(f"graphs(): host {t_host * 1e3:.1f} ms, device {t_dev * 1e3:.1f} ms ({c.count} pairs, "
              f"{batch.counts['bodies']} bodies)")
    targets = np.random.default_rng(0).standard_normal((batch.counts["bodies"], 6)).astype(np.float32)
    roll.device_graphs = False
    host = roll.graphs(c, None, targets)
    roll.device_graphs = True
    _compare(roll.graphs(c, None, targets), host)
    _compare(roll.graphs(c, None, torch.from_numpy(targets)), host)


def test_device_mismatch_raises():
    batch, stepper = _two_worlds()
    from physics.rollout import Rollout
    with pytest.raises(ValueError):
        Rollout(batch, stepper, torch_device="meta", device_graphs=True)


def test_network_rollout_device_equals_host(weights_path):
    import model as model_lib
    from physics.rollout import Rollout
    model, _, normaliser = model_lib.load(weights_path)
    rolls = []
    for dg in (True, False):
        batch, stepper = _two_worlds()
        batch.cmd_grab.zero_()
        rolls.append((batch, Rollout.fresh(batch, stepper, model=model, normaliser=normaliser, device_graphs=dg)))
    for _ in range(50):
        for _, r in rolls:
            r.step()
    (b1, r1), (b2, r2) = rolls
    for k in ("pos", "rot"):
        d = float(np.abs(b1.b[k].numpy() - b2.b[k].numpy()).max())
        print(f"{k}: device vs host {d:.2e}")
        assert d < 1e-5, k
    assert np.array_equal(r1.failures, r2.failures)
    assert r1.row == r2.row == 50
