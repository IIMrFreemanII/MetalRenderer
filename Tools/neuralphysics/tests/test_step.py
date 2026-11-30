"""The Warp step's stages against the engine's CPU traces (NeuralPhysicsTrainer export-worlds --trace 8): the broad
phase's partners and links, the colours, and (with the narrow phase) whole steps."""
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

from physics import broad, colour  # noqa: E402
from physics.layout import Batch, World  # noqa: E402

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
FIXTURES = sorted(WORLDS.glob("classic-*.safetensors")) + sorted(WORLDS.glob("all-*.safetensors")) \
    + sorted(WORLDS.glob("heldOut-*.safetensors"))
PILES = sorted(WORLDS.glob("piles-1-*.safetensors"))[:5]
FILES = FIXTURES + PILES
if not FILES:
    pytest.skip("no worlds files (NeuralPhysicsTrainer export-worlds --fixtures --trace 8)", allow_module_level=True)


def traced(path):
    w = World.load(path)
    return w, Batch.build([w], device="cpu")


def owned(pairs, counts):
    """Per entry: listed (slot < count) and owned (link == the entry)."""
    e = np.arange(pairs.shape[0])
    listed = (e % 16) < np.repeat(counts, 16)
    return listed, listed & (pairs[:, 2] == e)


@pytest.mark.parametrize("path", FILES, ids=lambda p: p.stem)
def test_broad_phase(path):
    w, batch = traced(path)
    steps = w.t["trace.before"].shape[0]
    for t in range(steps):
        batch.set_bodies(w.t["trace.before"][t])
        broad.broad_phase(batch)
        counts = batch.pair_count.numpy()
        want = w.t["trace.pairCounts"][t]
        assert np.array_equal(counts, want), f"step {t}: partner counts differ at bodies {np.nonzero(counts != want)[0][:10]}"
        pairs = w.t["trace.pairs"][t]
        listed, _ = owned(pairs, want)
        partner = batch.pair_partner.numpy()
        link = batch.pair_link.numpy()
        bad = np.nonzero(listed & (partner != pairs[:, 0]))[0]
        assert bad.size == 0, f"step {t}: partners differ at entries {bad[:10]}"
        bad = np.nonzero(listed & (link != pairs[:, 2]))[0]
        assert bad.size == 0, f"step {t}: links differ at entries {bad[:10]}"


@pytest.mark.parametrize("path", FILES, ids=lambda p: p.stem)
def test_colours(path):
    """From the CPU's pairs after beginStep (partners, links, contact counts), the colours equal the CPU's."""
    w, batch = traced(path)
    for t in range(w.t["trace.before"].shape[0]):
        batch.set_bodies(w.t["trace.before"][t])
        pairs = w.t["trace.pairs"][t]
        batch.pair_count.assign(w.t["trace.pairCounts"][t])
        batch.pair_partner.assign(np.ascontiguousarray(pairs[:, 0]))
        batch.pair_contacts.assign(np.ascontiguousarray(pairs[:, 1]))
        batch.pair_link.assign(np.ascontiguousarray(pairs[:, 2]))
        batch.pair_pad.assign(np.ascontiguousarray(pairs[:, 3]))
        starts, left = colour.colour_pairs(batch)
        listed, own = owned(pairs, w.t["trace.pairCounts"][t])
        live = own & (pairs[:, 1] > 0)
        pad = batch.pair_pad.numpy()
        want = w.t["trace.pairsAfter"][t][:, 3]
        bad = np.nonzero(live & (pad != want))[0]
        assert bad.size == 0, f"step {t}: colours differ at {bad[:10]}: {pad[bad[:10]]} vs {want[bad[:10]]}"


def _step_diffs(w, batch, t):
    """One Warp step from the CPU's state before step t, against the CPU's state after it."""
    from physics import narrow
    from physics.step import Stepper
    batch.set_bodies(w.t["trace.before"][t])
    batch.set_grabs(w.t["trace.grab"][t][None])
    Stepper(batch, narrow.narrow_phase).step()
    got = batch.body_words()
    want = w.t["trace.after"][t]
    gf, wf = got.view(np.float32), want.view(np.float32)
    moved = np.linalg.norm(gf[:, 0:3] - wf[:, 0:3], axis=1)
    q = np.abs(np.sum(gf[:, 4:8] * wf[:, 4:8], axis=1))
    turned = 2 * np.arccos(np.clip(q, 0, 1))
    dv = np.linalg.norm(gf[:, 8:11] - wf[:, 8:11], axis=1)
    flags = got[:, 29] != want[:, 29]
    return moved, turned, dv, flags, int((got != want).any(axis=1).sum())


@pytest.mark.parametrize("path", FILES, ids=lambda p: p.stem)
def test_steps(path):
    """Each traced step from the CPU's state, on Warp's CPU device: every body's words equal the CPU solver's, bit for
    bit (the port rounds as the engine's release build does: wmath's fused cross, a vec4's length). On CUDA the
    compiler fuses multiply-adds of its own, so there the steps agree within rounding instead."""
    pytest.importorskip("physics.narrow")
    w, batch = traced(path)
    worst = []
    for t in range(w.t["trace.before"].shape[0]):
        moved, turned, dv, flags, unequal = _step_diffs(w, batch, t)
        worst.append((t, moved.max(), np.percentile(moved, 99), turned.max(), dv.max(), int(flags.sum()), unequal))
    for t, m, p99, r, v, f, u in worst:
        print(f"{path.stem} step {t}: max {m * 1e3:.4f} mm, p99 {p99 * 1e3:.4f} mm, turn {r:.2e} rad, dv {v:.2e} m/s, "
              f"flags {f}, bodies not bit-equal {u}")
    assert sum(x[6] for x in worst) == 0, "a body's words differ from the CPU solver's after a step"


def test_batched_steps():
    """Three worlds in one batch step as each does alone (each world's words equal its CPU trace, bit for bit)."""
    pytest.importorskip("physics.narrow")
    from physics import narrow
    from physics.step import Stepper
    paths = [p for p in [WORLDS / "all-300000.safetensors", WORLDS / "classic-300100.safetensors"] + PILES[:1] if p.exists()]
    worlds = [World.load(p) for p in paths]
    batch = Batch.build(worlds, device="cpu")
    for t in [0, 4]:
        batch.set_bodies(np.concatenate([w.t["trace.before"][t] for w in worlds]))
        batch.set_grabs(np.stack([w.t["trace.grab"][t] for w in worlds]))
        Stepper(batch, narrow.narrow_phase).step()
        got = batch.body_words()
        at = 0
        for w in worlds:
            want = w.t["trace.after"][t]
            assert np.array_equal(got[at:at + len(want)], want), f"{w.name} step {t} in a batch"
            at += len(want)
