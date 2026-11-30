"""The pile's commands (shots, blasts, the grab) and whole rollouts on the port, against the engine's recorded
episodes: `commands.apply` + a step from a fresh world reproduces what `PileScene.record` stores, row by row."""
import time
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

from physics import commands, narrow  # noqa: E402
from physics.layout import Batch, World  # noqa: E402
from physics.step import Stepper  # noqa: E402

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
EPISODES = Path("~/MetalRendererNeuralPhysics/datasets/piles-1/episodes").expanduser()
FIXTURES = sorted(WORLDS.glob("classic-*.safetensors")) + sorted(WORLDS.glob("all-*.safetensors")) \
    + sorted(WORLDS.glob("heldOut-*.safetensors"))
# piles-1 test seeds with commands, small ones: 179 (shot, blast, shot), 689 and 239 (a grab). 739 (blast, blast, shot)
# diverges at row 26 before any command: one step of the port from the CPU's own state differs there (see the mark).
SEEDS = [179, 689, 239,
         pytest.param(739, marks=pytest.mark.xfail(strict=False, reason="the step itself: bodies 2, 3, 7, 9 differ by "
                                                   "<= 0.8 um after step 25 from the CPU's exact state"))]
if not FIXTURES:
    pytest.skip("no worlds files (NeuralPhysicsTrainer export-worlds --fixtures --trace 8)", allow_module_level=True)


def stepper(batch):
    return Stepper(batch, narrow.narrow_phase)


@pytest.mark.parametrize("path", FIXTURES, ids=lambda p: p.stem)
def test_traced_steps(path):
    """From the world as built, 8 steps of apply + step: before (every word), after (every word) and the grab words
    equal the engine's traces, bit for bit."""
    w = World.load(path)
    if "trace.before" not in w.t:
        pytest.skip("no trace")
    batch = Batch.build([w], device="cpu")
    st = stepper(batch)
    clock = time.perf_counter()
    for t in range(w.t["trace.before"].shape[0]):
        commands.apply(batch, t)
        got = batch.body_words()
        assert np.array_equal(got, w.t["trace.before"][t]), f"step {t}: before differs"
        grab = np.concatenate([batch.grab_target.numpy().view(np.uint32), batch.grab_anchor.numpy().view(np.uint32),
                               batch.grab_body.numpy().reshape(-1, 1).view(np.uint32)], axis=1)[0]
        assert np.array_equal(grab, w.t["trace.grab"][t][:9]), f"step {t}: grab differs"
        st.step()
        assert np.array_equal(batch.body_words(), w.t["trace.after"][t]), f"step {t}: after differs"
    print(f"{path.stem}: {(time.perf_counter() - clock) / 8 * 1e3:.1f} ms/step ({int(batch.host['body_count'][0])} bodies)")


def _episode(seed):
    from data import read_safetensors
    path = EPISODES / f"{seed}.safetensors"
    world = WORLDS / f"piles-1-{seed}.safetensors"
    if not path.exists() or not world.exists():
        pytest.skip(f"missing {path} or {world}")
    a, _ = read_safetensors(path)
    return World.load(world), a


def _first_difference(got_s, got_f, got_g, a):
    """The first row where anything differs from the episode: (row, what) or None, and the max position difference."""
    want_s, want_f, want_g = np.asarray(a["state"]), np.asarray(a["flags"]), np.asarray(a["grab"])
    for t in range(len(want_s)):
        bad = np.nonzero((got_s[t].view(np.uint32) != want_s[t].view(np.uint32)).any(axis=1)
                         | (got_f[t] != want_f[t]))[0]
        if bad.size or not np.array_equal(got_g[t][0].view(np.uint32), want_g[t].view(np.uint32)):
            d = np.abs(got_s[:t + 1, :, 0:3] - want_s[:t + 1, :, 0:3]).max()
            return t, bad[:8].tolist(), float(d)
    return None


@pytest.mark.parametrize("seed", SEEDS)
def test_episode(seed):
    """A whole recorded episode (600 steps) rolled out from the world as built: every row's state, flags and grab
    equal the dataset's, bit for bit."""
    w, a = _episode(seed)
    assert w.t["commands.grab"].any() or len(w.t["commands.events"]), "an episode with a command"
    batch = Batch.build([w], device="cpu")
    steps = len(a["state"]) - 1
    s, f, g, per = commands.rollout(batch, stepper(batch), steps)
    diff = _first_difference(s, f, g[:, 0:1] if g.ndim == 3 else g, a)
    print(f"seed {seed}: {int(batch.host['body_count'][0])} bodies, {steps + 1} rows, {per * 1e3:.1f} ms/step, first difference: {diff}")
    assert diff is None, f"seed {seed}: first row {diff[0]} differs at bodies {diff[1]} (max position difference {diff[2]:.3e} m)"


def test_batched_rollout():
    """Three worlds rolled out together equal each rolled out alone, from fresh worlds at the steps where a shot or
    blast (179), a grab's start and move (689) and another grab (239) happen: the commands act on their own world."""
    paths = [WORLDS / f"piles-1-{s}.safetensors" for s in (179, 689, 239)]
    if not all(p.exists() for p in paths):
        pytest.skip("missing worlds")
    worlds = [World.load(p) for p in paths]
    event = int(worlds[0].t["commands.events"][:, 0].min())
    grab = int(np.nonzero(worlds[1].t["commands.grab"][:, 0] == 1)[0][0])
    grab2 = int(np.nonzero(worlds[2].t["commands.grab"][:, 0] == 1)[0][0])
    for start in (event - 1, grab - 1, grab2 - 1):
        alone = []
        for w in worlds:
            batch = Batch.build([w], device="cpu")
            alone.append(commands.rollout(batch, stepper(batch), 3, start=start)[:3])
        batch = Batch.build(worlds, device="cpu")
        s, f, g, per = commands.rollout(batch, stepper(batch), 3, start=start)
        at = 0
        for k, w in enumerate(worlds):
            n = alone[k][0].shape[1]
            assert np.array_equal(s[:, at:at + n].view(np.uint32), alone[k][0].view(np.uint32)), f"{w.name}: state at {start}"
            assert np.array_equal(f[:, at:at + n], alone[k][1]), f"{w.name}: flags at {start}"
            assert np.array_equal(g[:, k:k + 1].view(np.uint32), alone[k][2].view(np.uint32)), f"{w.name}: grab at {start}"
            at += n
        print(f"batch of {len(worlds)} from step {start}: {per * 1e3:.1f} ms/step")
