"""losses.py: the corrective targets, the items' weights, the Huber loss and the penetration penalty (Finetune.swift)."""
import numpy as np
import torch

import losses
from conftest import ROWS
from features import build_graphs


def _graphs(classic269, normaliser, rows=ROWS):
    ep, ct, cs = classic269
    return build_graphs({269: ep}, {269: ct}, {269: cs}, [(269, t) for t in rows], scale=normaliser)


def test_corrective_at_the_true_pose_is_the_episodes_target(classic269):
    ep, _, _ = classic269
    u, targets = ep.motion
    x = np.asarray(ep.state)
    for t in (0, 1, 30, 120, 300, ep.steps - 1):
        got, drift = losses.corrective_targets(x[t, :, 0:3], x[t, :, 3:7], u[t], x[t], x[t + 1])
        np.testing.assert_allclose(got, targets[t], rtol=0, atol=1e-5)
        assert float(np.abs(drift).max()) == 0.0


def test_corrective_steers_back_from_a_displaced_pose(classic269):
    ep, _, _ = classic269
    u, _ = ep.motion
    x = np.asarray(ep.state)
    t = 60
    off = np.zeros_like(x[t, :, 0:3])
    off[:, 1] = 0.01
    got, drift = losses.corrective_targets(x[t, :, 0:3] + off, x[t, :, 3:7], u[t], x[t], x[t + 1])
    np.testing.assert_allclose(drift, 0.01, rtol=1e-4)
    want = (x[t + 1, :, 0:3] - (x[t, :, 0:3] + off)) / np.float32(1 / 60) - u[t, :, 0:3]
    np.testing.assert_allclose(got[:, 0:3], want, rtol=0, atol=2e-4)


def test_item_weights():
    moving = np.array([1, 1, 1, 0, 1], np.float32)
    drift = np.array([0.0, 0.2, 0.004, 9.0, 0.0], np.float32)
    radius = np.array([0.1, 0.1, 0.005, 0.1, 0.1], np.float32)     # limit 0.5 x max(r, 0.01): 0.05, 0.05, 0.005
    rest = np.array([False, False, False, True, True])
    w, keep, counts = losses.item_weights(moving, drift, radius, rest, 0.5, 10)
    np.testing.assert_array_equal(keep, [1, 0, 1, 0, 1])
    np.testing.assert_array_equal(w, [1, 0, 1, 0, 10])
    assert counts == {"bodies": 4, "dropped": 1, "resting": 1}


def test_huber_with_unit_weights_is_trains(classic269, weights_path):
    import model as model_lib
    import train
    _, _, normaliser = model_lib.load(weights_path)
    g = _graphs(classic269, normaliser)
    out = g.targets + 0.7 * torch.randn_like(g.targets)
    np.testing.assert_allclose(losses.huber(out, g, g.moving).item(), train.huber_loss(out, g, 1.0).item(), rtol=1e-6)


def test_penetration_of_the_true_motion_is_small(classic269, weights_path):
    """Swift printed the penalty of its first batch's targets (rest-a: 0.0011). On a settled pile the true motion costs
    nothing (with the normals reversed, resting contacts would read as closing: about 0.3); through the drop's impacts
    some (rows 0-60 of classic-269: 0.04-0.27; the solver's substeps part bodies within the step)."""
    import model as model_lib
    _, _, normaliser = model_lib.load(weights_path)
    scales = losses.Scales(normaliser)
    settled = _graphs(classic269, normaliser, rows=[120, 240, 480])
    assert losses.penetration(settled.targets, settled, scales).item() < 1e-3
    flipped = _graphs(classic269, normaliser, rows=[120, 240, 480])
    raw = flipped.edges * scales.edge_std + scales.edge_mean
    raw[:, 5:8] = -raw[:, 5:8]
    flipped.edges = (raw - scales.edge_mean) / scales.edge_std
    assert losses.penetration(flipped.targets, flipped, scales).item() > 0.1
    g = _graphs(classic269, normaliser)
    p_true = losses.penetration(g.targets, g, scales).item()
    assert p_true < 0.2, p_true
    # Every moving body sent down at 2 m/s more than its true motion overlaps its floor and its neighbours below.
    down = torch.zeros_like(g.targets)
    down[:, 1] = -2.0 / scales.target_std[1]
    p_down = losses.penetration(g.targets + down * g.moving[:, None], g, scales).item()
    assert p_down > 50 * p_true, (p_true, p_down)
