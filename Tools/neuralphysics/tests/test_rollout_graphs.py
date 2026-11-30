"""The port's rollout (physics/rollout.py) against the app's: the graphs the app's CPU path writes (ExportFixtures
.writeGraphs), the true motion replayed through the moves (RolloutTests), and the network's rollout and output."""
import json
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

import torch  # noqa: E402

import data as data_lib  # noqa: E402
import model as model_lib  # noqa: E402
from conftest import ROWS, need  # noqa: E402
from physics import narrow  # noqa: E402
from physics.layout import Batch, World  # noqa: E402
from physics.rollout import Rollout  # noqa: E402
from physics.step import Stepper  # noqa: E402

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()


def _batch(*names):
    paths = [WORLDS / f"{n}.safetensors" for n in names]
    need(*paths)
    batch = Batch.build([World.load(p) for p in paths], device="cpu")
    return batch, Stepper(batch, narrow.narrow_phase)


def test_graphs_equal_the_apps(classic269, graphs_file):
    """Gate 2: classic-269 stepped by the solver on the port, the graphs at the fixture's rows equal the app's."""
    arrays, meta = graphs_file
    scale = json.loads(meta["normaliser"])
    ep = classic269[0]
    batch, stepper = _batch("classic-269")
    batch.cmd_grab.zero_()
    roll = Rollout.fresh(batch, stepper)
    worst_n = worst_e = 0.0
    first = None
    at = {"t": 0}

    def hook(r, collected):
        nonlocal worst_n, worst_e
        t = at["t"]
        if t not in ROWS:
            return
        g = r.graphs(collected, scale=scale)
        nodes, edges = np.array(arrays[f"graph.{t}.nodes"]), np.array(arrays[f"graph.{t}.edges"])
        assert g.nodes.shape == nodes.shape and g.edges.shape == edges.shape, t
        assert np.array_equal(g.senders.numpy(), np.array(arrays[f"graph.{t}.senders"])), t
        assert np.array_equal(g.receivers.numpy(), np.array(arrays[f"graph.{t}.receivers"])), t
        dn = float(np.abs(g.nodes.numpy() - nodes).max())
        de = float(np.abs(g.edges.numpy() - edges).max())
        print(f"row {t}: nodes {dn:.2e}, edges {de:.2e}")
        worst_n, worst_e = max(worst_n, dn), max(worst_e, de)

    for t in range(max(ROWS) + 1):
        at["t"] = t
        if first is None and t < ep.state.shape[0]:
            pos, rot = batch.b["pos"].numpy()[:, 0:3], batch.b["rot"].numpy()
            dx = float(np.abs(pos - ep.state[t][:, 0:3]).max())
            dq = float(np.abs(rot - ep.state[t][:, 3:7]).max())
            if dx > 0 or dq > 0:
                first = t
                print(f"the port's state first differs from the fixture episode at row {t}: pos {dx:.2e}, rot {dq:.2e}")
        roll.solver_step(hook)
    print(f"worst: nodes {worst_n:.2e}, edges {worst_e:.2e}; state first differs at {first}")
    assert worst_n < 1e-5 and worst_e < 1e-5


def _fixture_episode(name):
    path = Path("~/MetalRendererNeuralPhysics/fixtures/contacts").expanduser() / f"{name}.safetensors"
    need(path)
    a, _ = data_lib.read_safetensors(path)
    return data_lib.Episode(0, a["state"], a["flags"], a["grab"], a["kicks"])


def test_true_motion_replays_the_episode():
    """Gate 3: the episode's own step velocities as the network's output reproduce the episode (RolloutTests: 200
    steps of a small pile with a shot and a blast; here all-300002, 43 bodies, its blast at row 86)."""
    # (On a big pile the bounds don't hold to 200 steps: classic-269's 182 bodies drift 1.2 mm by row 186, as a body
    # or two sleeps a step apart from the engine's -- the move's step end reads the contacts of the step's start, not
    # the solver's refreshed ones -- and stays while the episode's body creeps on. So would the Swift test's.)
    ep = _fixture_episode("all-300002")
    steps = 200
    B = ep.bodies
    u, _ = ep.motion
    batch, stepper = _batch("all-300002")
    window = np.stack([u[max(0 - 2 + k, 0)] for k in range(3)])
    roll = Rollout.from_rows(batch, stepper, ep.state[0], ep.flags[0], ep.grab[0:1], window, 0, pulls_grab=False)
    spin = np.maximum(batch.constants[:, 12], np.float32(0.01))
    worst = worst_turn = 0.0
    differ = asleep = 0
    for t in range(steps):
        c = roll.begin()
        g = roll.graphs(c)
        x = roll.window_pos.numpy()
        q = roll.window_rot.numpy()
        ut = roll.window_u.numpy()[2]
        y1, y0 = ep.state[t + 1], ep.state[t]
        v1 = data_lib.step_velocity(x, y1[:, 0:3])
        w1 = data_lib.step_angular(q, y1[:, 3:7])
        targets = np.concatenate([v1 - ut[:, 0:3], w1 - ut[:, 3:6]], axis=1).astype(np.float32)
        drift = np.sqrt(((x - y0[:, 0:3]) ** 2).sum(-1))
        assert drift.max() < 1e-3, f"row {t}"
        out = targets.copy()
        out[:, 3:6] *= spin[:, None]
        roll.move(out, g.moving.numpy())
        roll.finish()
        assert roll.row == t + 1
        pos, rot = batch.b["pos"].numpy()[:, 0:3], batch.b["rot"].numpy()
        worst = max(worst, float(np.sqrt(((pos - y1[:, 0:3]) ** 2).sum(-1)).max()))
        worst_turn = max(worst_turn, float((1 - np.abs((rot * y1[:, 3:7]).sum(-1))).max()))
        flags = batch.b["info"].numpy()[:, 1]
        differ += int(((flags & 1) != (ep.flags[t + 1] & 1)).sum())
        asleep += int(((flags & 1) != 0).sum())
    print(f"replay: position {worst:.2e} m, rotation {worst_turn:.2e}, sleep differs {differ}/{steps * B}, asleep {asleep}")
    assert worst < 1e-3
    assert worst_turn < 1e-6
    assert differ < 0.01 * steps * B
    assert asleep > 0
    assert roll.failures.sum() == 0


def test_network_rollout(weights_path, graphs_file):
    """Gate 4: the app's weights step two worlds at once: finite poses, no failures; and the first graph's output is
    the app's."""
    model, _, normaliser = model_lib.load(weights_path)
    batch, stepper = _batch("classic-269", "all-300001")
    roll = Rollout.fresh(batch, stepper, model=model, normaliser=normaliser)
    for _ in range(20):
        roll.step()
    for k in ("pos", "rot", "vel", "ang"):
        assert np.isfinite(batch.b[k].numpy()).all(), k
    assert roll.failures.sum() == 0
    assert roll.row == 20

    arrays, _ = graphs_file
    batch, stepper = _batch("classic-269")
    batch.cmd_grab.zero_()
    roll = Rollout.fresh(batch, stepper, model=model, normaliser=normaliser)
    g = roll.graphs(roll.begin(), scale=normaliser)
    out = roll.predict(g)
    expect = (np.array(arrays["graph.0.output"]) * np.array(normaliser["targetStd"], np.float32)
              + np.array(normaliser["targetMean"], np.float32))
    assert out.shape == expect.shape
    d = float(np.abs(out - expect).max())
    print(f"predict vs the app's graph.0.output (unscaled): {d:.2e}")
    assert d < 1e-4


def test_network_rollout_holds_the_grab(weights_path):
    """The grab's hold (Rollout.hold) on a network rollout: piles-1-239 (52 bodies), its grab from step 188, 200
    network steps: finite, no failures, and the held body pulled along (its anchor near the target while held)."""
    model, _, normaliser = model_lib.load(weights_path)
    batch, stepper = _batch("piles-1-239")
    roll = Rollout.fresh(batch, stepper, model=model, normaliser=normaliser)
    held_steps, worst_gap = 0, 0.0
    for _ in range(200):
        roll.step()
        tg = batch.grab_target.numpy()[0]
        if tg[3] > 0:
            i = int(batch.grab_body.numpy()[0])
            p, q = batch.b["pos"].numpy()[i, 0:3], batch.b["rot"].numpy()[i]
            a = batch.grab_anchor.numpy()[0, 0:3]
            t = 2.0 * np.cross(q[0:3], a)
            anchor = p + a + q[3] * t + np.cross(q[0:3], t)
            worst_gap = max(worst_gap, float(np.linalg.norm(anchor - tg[0:3])))
            held_steps += 1
    pos = batch.b["pos"].numpy()
    print(f"hold: {held_steps} held steps, the anchor at most {worst_gap * 100:.2f} cm from the target")
    assert held_steps > 0
    assert np.isfinite(pos).all() and np.isfinite(batch.b["rot"].numpy()).all()
    assert roll.failures.sum() == 0
    assert worst_gap < 0.05
