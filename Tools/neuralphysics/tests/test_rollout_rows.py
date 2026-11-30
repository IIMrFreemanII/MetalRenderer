"""Per-world rows in the port's rollout (physics/rollout.py, physics/commands.py): worlds batched at different rows
step as each alone, `commands.apply` with an array of rows is the int's, and a wake is per world."""
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

import data as data_lib  # noqa: E402
from conftest import DATASET, need  # noqa: E402
from physics import commands, narrow  # noqa: E402
from physics.layout import Batch, World  # noqa: E402
from physics.rollout import Rollout  # noqa: E402
from physics.step import Stepper  # noqa: E402

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
KEYS = ("pos", "rot", "vel", "ang", "ppos", "prot", "info")


def _setup(seeds):
    paths = [WORLDS / f"piles-1-{s}.safetensors" for s in seeds]
    need(*paths, DATASET / "index.json")
    batch = Batch.build([World.load(p) for p in paths], device="cpu")
    ds = data_lib.Dataset(DATASET)
    return batch, Stepper(batch, narrow.narrow_phase), [ds.episode(s) for s in seeds]


def _rows(eps, rows):
    """(state, flags, grab, window u) of the episodes at their rows, worlds' bodies in a row."""
    state = np.concatenate([e.state[r] for e, r in zip(eps, rows)])
    flags = np.concatenate([e.flags[r] for e, r in zip(eps, rows)])
    grab = np.stack([np.asarray(e.grab[r], np.float32).reshape(8) for e, r in zip(eps, rows)])
    window = np.concatenate([np.stack([e.motion[0][max(r - 2 + k, 0)] for k in range(3)]) for e, r in zip(eps, rows)],
                            axis=1)
    return state, flags, grab, window


def _replay(roll, eps, steps):
    """`steps` of the true motion through the moves: each world's targets from its episode at its own row."""
    batch = roll.batch
    spin = np.maximum(batch.constants[:, 12], np.float32(0.01))
    bf, bc = batch.host["body_first"], batch.host["body_count"]
    for _ in range(steps):
        c = roll.begin()
        g = roll.graphs(c)
        x, q, ut = roll.window_pos.numpy(), roll.window_rot.numpy(), roll.window_u.numpy()[2]
        out = np.zeros((batch.counts["bodies"], 6), np.float32)
        for w, e in enumerate(eps):
            sl = slice(bf[w], bf[w] + bc[w])
            y1 = e.state[int(roll.rows[w]) + 1]
            v1 = data_lib.step_velocity(x[sl], y1[:, 0:3])
            w1 = data_lib.step_angular(q[sl], y1[:, 3:7])
            out[sl, 0:3] = v1 - ut[sl, 0:3]
            out[sl, 3:6] = (w1 - ut[sl, 3:6]) * spin[sl, None]
        roll.move(out, g.moving.numpy())
        roll.finish()


def _state(batch):
    """(info.x is a body's global index: left out, as it differs between a batch and a world alone)."""
    return {k: (batch.b[k].numpy()[:, 1:] if k == "info" else batch.b[k].numpy()).copy() for k in KEYS}


def test_worlds_at_different_rows_equal_each_alone():
    seeds, rows, steps = [179, 119], [110, 170], 20   # (a shot at row 120 of the first, at 179 of the second)
    batch, stepper, eps = _setup(seeds)
    args = _rows(eps, rows)
    roll = Rollout.from_rows(batch, stepper, *args, np.array(rows), wake=np.array([False, True]))
    _replay(roll, eps, steps)
    assert list(roll.rows) == [r + steps for r in rows]
    both = _state(batch)
    assert roll.failures.sum() == 0
    for w, (s, r) in enumerate(zip(seeds, rows)):
        b1, st1, e1 = _setup([s])
        r1 = Rollout.from_rows(b1, st1, *_rows(e1, [r]), r, wake=(w == 1))
        _replay(r1, e1, steps)
        assert r1.row == r + steps
        lo, n = int(batch.host["body_first"][w]), int(batch.host["body_count"][w])
        one = _state(b1)
        for k in KEYS:
            assert np.array_equal(both[k][lo:lo + n], one[k]), (s, k)


def test_load_again_in_place_equals_a_new_rollout():
    seeds = [179, 119]
    batch, stepper, eps = _setup(seeds)
    roll = Rollout.from_rows(batch, stepper, *_rows(eps, [0, 0]), 0)
    _replay(roll, eps, 3)
    bufs = (roll.window_u, roll._failures, roll._failed)
    rows = [110, 170]
    roll.load(*_rows(eps, rows), np.array(rows))
    assert all(a is b for a, b in zip((roll.window_u, roll._failures, roll._failed), bufs))
    _replay(roll, eps, 5)
    a = _state(batch)
    b2, s2, e2 = _setup(seeds)
    r2 = Rollout.from_rows(b2, s2, *_rows(e2, rows), np.array(rows))
    _replay(r2, e2, 5)
    b = _state(b2)
    for k in KEYS:
        assert np.array_equal(a[k], b[k]), k


def test_apply_int_row_equals_equal_rows():
    seeds = [109, 179]   # (a grab from row 129 of the first, shots in the second)
    out = {}
    for kind in ("int", "array"):
        batch, _, eps = _setup(seeds)
        batch.load_rows(*_rows(eps, [120, 120])[:3])
        for r in (125, 129, 130, 236):
            commands.apply(batch, r if kind == "int" else np.array([r, r]))
            out[kind, r] = (_state(batch), batch.grab_target.numpy().copy(), batch.grab_body.numpy().copy())
    for r in (125, 129, 130, 236):
        (s1, t1, b1), (s2, t2, b2) = out["int", r], out["array", r]
        for k in KEYS:
            assert np.array_equal(s1[k], s2[k]), (r, k)
        assert np.array_equal(t1, t2) and np.array_equal(b1, b2), r
    assert out["int", 130][1][0, 3] > 0   # (the grab ran: held at 130)


def test_apply_mixed_rows_is_each_world_at_its_own():
    seeds = [109, 179]
    batch, _, eps = _setup(seeds)
    start = [120, 230]
    rows = np.array([129, 236])
    batch.load_rows(*_rows(eps, start)[:3])
    commands.apply(batch, rows)
    mixed, grab = _state(batch), batch.grab_target.numpy().copy()
    for w, s in enumerate(seeds):
        b1, _, e1 = _setup([s])
        b1.load_rows(*_rows(e1, [start[w]])[:3])
        commands.apply(b1, int(rows[w]))
        lo, n = int(batch.host["body_first"][w]), int(batch.host["body_count"][w])
        one = _state(b1)
        for k in KEYS:
            assert np.array_equal(mixed[k][lo:lo + n], one[k]), (s, k)
        assert np.array_equal(grab[w], b1.grab_target.numpy()[0])
    assert grab[0][3] > 0   # (the first world's grab began at 129)


def test_wake_is_per_world():
    seeds = [129, 139]   # (settled piles late in the episode: sleepers)
    batch, stepper, eps = _setup(seeds)
    rows = [599, 599]
    args = (*_rows(eps, rows), np.array(rows))
    roll = Rollout.from_rows(batch, stepper, *args)
    before = batch.b["info"].numpy()[:, 1] & 1
    bf, bc = batch.host["body_first"], batch.host["body_count"]
    assert before.sum() > 0
    vel0 = batch.b["vel"].numpy().copy()
    roll.load(*args, wake=np.array([False, True]))
    after = batch.b["info"].numpy()[:, 1] & 1
    w0, w1 = slice(bf[0], bf[0] + bc[0]), slice(bf[1], bf[1] + bc[1])
    assert np.array_equal(after[w0], before[w0])
    assert before[w1].sum() > 0 and after[w1].sum() == 0
    assert np.array_equal(batch.b["vel"].numpy()[w0], vel0[w0])
    roll.load(*args, wake=True)
    assert (batch.b["info"].numpy()[:, 1] & 1).sum() == 0
    roll.load(*args, wake=False)
    assert np.array_equal(batch.b["info"].numpy()[:, 1] & 1, before)
