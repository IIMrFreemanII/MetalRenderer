"""The Warp narrow phase against the engine's CPU contacts (worlds files with traces from `export-worlds --trace 8`):
every owned entry's contact count equal and its contacts (normal+separation, both anchors) within 1e-5."""
import sys
from pathlib import Path

import numpy as np
import pytest
import warp as wp

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
wp.config.quiet = True

from physics.layout import Batch, World   # noqa: E402
from physics.narrow import narrow_phase   # noqa: E402

WORLDS = Path.home() / "MetalRendererNeuralPhysics" / "worlds"
TOL = 1e-5
FIXTURES = sorted([p.stem for pat in ("classic-*", "all-*", "heldOut-*") for p in WORLDS.glob(pat + ".safetensors")])
PILES = [f"piles-1-{s}" for s in (9, 19, 29, 39, 49)]
NAMES = FIXTURES + PILES


def load(name):
    path = WORLDS / f"{name}.safetensors"
    if not path.exists():
        pytest.skip(f"missing {path}")
    return World.load(path)


def set_pairs(batch, worlds, t):
    """Pair arrays of every world from the traces of step t (world-local codes and links)."""
    counts = np.concatenate([w.t["trace.pairCounts"][t] for w in worlds]).astype(np.uint32)
    pairs = np.concatenate([w.t["trace.pairs"][t] for w in worlds]).astype(np.uint32)
    batch.pair_count.assign(counts)
    batch.pair_partner.assign(np.ascontiguousarray(pairs[:, 0]))
    batch.pair_link.assign(np.ascontiguousarray(pairs[:, 2]))
    batch.pair_contacts.zero_()
    for a in (batch.c_normal, batch.c_anchor_a, batch.c_anchor_b, batch.c_lambda):
        a.zero_()
    return counts, pairs


def owned_mask(worlds, batch, counts, pairs):
    """Entries (global) that are listed and whose link is their own world-local index."""
    out = []
    for w, world in enumerate(worlds):
        b0 = int(batch.host["body_first"][w])
        nb = int(batch.host["body_count"][w])
        e = np.arange(nb * 16)
        listed = (e % 16) < counts[b0:b0 + nb][e // 16]
        own = listed & (pairs[b0 * 16:(b0 + nb) * 16, 2] == e)
        out.append(own)
    return np.concatenate(out)


def run_step(worlds, t, batch=None):
    """Run step t of the worlds in one batch; returns (batch, owned mask, contacts words per world, counts)."""
    batch = batch or Batch.build(worlds, device="cpu")
    batch.set_bodies(np.concatenate([w.t["trace.before"][t] for w in worlds]))
    counts, pairs = set_pairs(batch, worlds, t)
    own = owned_mask(worlds, batch, counts, pairs)
    narrow_phase(batch, refresh=False)
    return batch, own


def contacts_of(batch):
    """[entries, 4 contacts, 12] of normal, anchorA, anchorB."""
    n = np.concatenate([batch.c_normal.numpy(), batch.c_anchor_a.numpy(), batch.c_anchor_b.numpy()], axis=1)
    lam = batch.c_lambda.numpy()
    return n.reshape(-1, 4, 12), lam


def compare(worlds, t, batch, own, stats):
    got, lam = contacts_of(batch)
    got_counts = batch.pair_contacts.numpy()
    b0 = 0
    for w, world in enumerate(worlds):
        nb = int(batch.host["body_count"][w])
        sl = slice(b0 * 16, (b0 + nb) * 16)
        o = own[sl]
        ref_counts = world.t["trace.pairs"][t][:, 1]
        ref = world.t["trace.contacts"][t].view(np.float32).reshape(-1, 4, 16)[:, :, 0:12]
        assert (got_counts[sl][o] == ref_counts[o]).all(), f"{world.name} step {t}: contact counts differ"
        idx = np.nonzero(o)[0]
        worst = 0.0
        for e in idx:
            c = int(ref_counts[e])
            if c:
                d = np.abs(got[sl][e, :c] - ref[e, :c]).max()
                worst = max(worst, float(d))
                assert (lam[sl][e, :c] == 0).all()
        s = stats.setdefault(world.name, [0.0, 0])
        s[0] = max(s[0], worst)
        s[1] += len(idx)
        b0 += nb


@pytest.mark.parametrize("name", NAMES)
def test_contacts_equal_the_engines(name):
    world = load(name)
    stats = {}
    batch = Batch.build([world], device="cpu")
    for t in range(world.t["trace.before"].shape[0]):
        batch, own = run_step([world], t, batch)
        compare([world], t, batch, own, stats)
    worst, n = stats[world.name]
    print(f"\n{name}: worst diff {worst:.3g} over {n} entries (8 steps)")
    assert worst <= TOL


def test_batched_equals_alone():
    names = [NAMES[0], NAMES[len(FIXTURES) // 2], PILES[0]]
    worlds = [load(n) for n in names]
    stats = {}
    batch = Batch.build(worlds, device="cpu")
    for t in (0, 3):
        batch, own = run_step(worlds, t, batch)
        compare(worlds, t, batch, own, stats)
    for k, (worst, n) in stats.items():
        print(f"\nbatched {k}: worst diff {worst:.3g} over {n} entries")
        assert worst <= TOL
