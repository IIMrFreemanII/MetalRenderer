"""Rebuild the fixture rows' graphs from classic seed 269's recorded rows and contacts (no noise) and compare with the
graphs the app's CPU network path built (ExportFixtures.writeGraphs: a solver-stepped world, the Rollout window,
GraphWriter with the weights' normaliser).

Edge order: the same as the fixture's (the pairs' order, two per body pair), so senders/receivers are compared equal."""
import json

import numpy as np
import torch

from conftest import ROWS
from data import Episode, Contacts
from features import Noise, build_graphs


def _build(classic269, items, scale, **kw):
    ep, ct, cs = classic269
    return build_graphs({269: ep}, {269: ct}, {269: cs}, [(269, t) for t in items], scale=scale, **kw)


def test_fixture_graphs(classic269, graphs_file):
    arrays, meta = graphs_file
    scale = json.loads(meta["normaliser"])
    worst_n = worst_e = 0.0
    for t in ROWS:
        g = _build(classic269, [t], scale)
        nodes, edges = np.array(arrays[f"graph.{t}.nodes"]), np.array(arrays[f"graph.{t}.edges"])
        assert g.nodes.shape == nodes.shape and g.edges.shape == edges.shape, t
        assert np.array_equal(g.senders.numpy(), np.array(arrays[f"graph.{t}.senders"])), t
        assert np.array_equal(g.receivers.numpy(), np.array(arrays[f"graph.{t}.receivers"])), t
        dn = float(np.abs(g.nodes.numpy() - nodes).max())
        de = float(np.abs(g.edges.numpy() - edges).max())
        print(f"row {t}: nodes {dn:.2e}, edges {de:.2e}")
        worst_n, worst_e = max(worst_n, dn), max(worst_e, de)
    print(f"worst: nodes {worst_n:.2e}, edges {worst_e:.2e}")
    assert worst_n < 1e-5 and worst_e < 1e-5


def test_batch_is_concat_of_singles(classic269, graphs_file):
    _, meta = graphs_file
    scale = json.loads(meta["normaliser"])
    items = [30, 60, 480]
    batch = _build(classic269, items, scale)
    singles = [_build(classic269, [t], scale) for t in items]
    n = e = 0
    for s in singles:
        N, E = s.nodes.shape[0], s.edges.shape[0]
        assert torch.equal(batch.nodes[n:n + N], s.nodes)
        assert torch.equal(batch.edges[e:e + E], s.edges)
        assert torch.equal(batch.senders[e:e + E], s.senders + n)
        assert torch.equal(batch.receivers[e:e + E], s.receivers + n)
        n, e = n + N, e + E
    assert batch.node_starts.tolist()[0] == 0 and batch.node_starts[-1] == n
    # the CSR: edge ids by receiver, each node's in the edges' order
    r = batch.receivers[batch.incoming]
    assert bool((r[1:] >= r[:-1]).all())
    assert int(batch.incoming_starts[-1]) == e


def test_moving_rule(classic269, graphs_file):
    """moving = flags & (asleep | disabled | kinematic) == 0 (seed 269 has no grab, so no held body), the targets of
    the others 0; and it agrees with the fixture's asleep feature (node column 40: scaled)."""
    arrays, meta = graphs_file
    scale = json.loads(meta["normaliser"])
    ep, ct, _ = classic269
    for t in ROWS:
        g = _build(classic269, [t], scale)
        flags = np.array(ct.flags[t])
        expect = ((flags & 7) == 0).astype(np.float32)
        assert np.array_equal(g.moving.numpy(), expect)
        assert (g.targets[g.moving == 0] == 0).all()
        asleep = np.array(arrays[f"graph.{t}.nodes"])[:, 40] * scale["nodeStd"][40] + scale["nodeMean"][40] > 0.5
        assert not (asleep & (g.moving.numpy() > 0)).any()
        assert np.array_equal(asleep, (flags & 1) != 0)
    assert g.moving.sum() > 0


def test_unscaled_then_scaled(classic269, graphs_file):
    _, meta = graphs_file
    scale = json.loads(meta["normaliser"])
    raw = _build(classic269, [60], None)
    sc = _build(classic269, [60], scale)
    mean, std = np.float32(scale["nodeMean"]), np.float32(scale["nodeStd"])
    assert np.allclose(sc.nodes.numpy(), (raw.nodes.numpy() - mean) / std, atol=1e-5)


def test_noise(classic269):
    n = Noise(linear=0.05, angular=0.2)
    clean = _build(classic269, [60] * 8, None)
    noisy = _build(classic269, [60] * 8, None, noise=n, rng=np.random.default_rng(0))
    mv = clean.moving.bool()
    assert torch.equal(clean.moving, noisy.moving)
    # only moving bodies' history and targets change
    still = ~mv
    assert torch.equal(clean.nodes[still], noisy.nodes[still])
    assert torch.equal(clean.targets[still], noisy.targets[still])
    # the noise on the newest linear entry: a walk of 3 steps of sd linear/sqrt(3): sd = linear
    d = (noisy.nodes - clean.nodes)[mv][:, 0:3]
    assert abs(float(d.std()) - 0.05) < 0.005
    # the targets move the other way by the same walk (linear part)
    dt = (noisy.targets - clean.targets)[mv][:, 0:3]
    assert torch.allclose(dt, -d, atol=1e-6)
    # the oldest entry's walk is one step: sd linear/sqrt(3)
    d2 = (noisy.nodes - clean.nodes)[mv][:, 12:15]
    assert abs(float(d2.std()) - 0.05 / np.sqrt(3)) < 0.005
    # edges differ (their velocities use the noisy history), their geometry doesn't
    assert torch.equal(clean.edges[:, 0:15], noisy.edges[:, 0:15])
    assert not torch.equal(clean.edges[:, 15:18], noisy.edges[:, 15:18])
    again = _build(classic269, [60] * 8, None, noise=n, rng=np.random.default_rng(0))
    assert torch.equal(noisy.nodes, again.nodes)
