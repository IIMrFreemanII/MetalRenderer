"""Rollout fine-tuning's targets, weights and losses: Sources/NeuralPhysicsTrainer/Finetune.swift (`penetration`,
`huberLoss`, the items' weights) and Sources/NeuralPhysics/Rollout.swift (`correctiveTargets`), on flat arrays.

Targets and the window are in m/s and rad/s (Rollout.graphs scales them: angular times the spin radius, then the
normaliser). The losses read a features.Graph (scaled) and the network's output (scaled), as train.py's do.
"""
from __future__ import annotations

import numpy as np
import torch

from data import STEP_LENGTH, step_angular, step_velocity

ASLEEP, DISABLED = 1, 4   # PhysicsWorld.asleep, disabledBit


# ---------------------------------------------------------------------------------------------- targets and weights

def corrective_targets(pos, quat, u_now, true_now, true_next):
    """Rollout.correctiveTargets for every body at once: what takes each body from where it is to its true pose at the
    next row, as targets (the step velocity to there less the window's u(t); angular likewise), and how far it is from
    its true pose now (m).

    pos [n,3], quat [n,4] (xyzw): the bodies' poses as the step starts (the rollout's window, captured at begin);
    u_now [n,6]: the window's u(t), w(t) (m/s, rad/s); true_now, true_next [n,13]: the episode's state rows at each
    body's world's row t and t+1 (position, rotation xyzw, velocity, angular).
    Returns (targets [n,6] float32, drift [n] float32)."""
    pos = np.asarray(pos, np.float32)
    quat = np.asarray(quat, np.float32)
    u_now = np.asarray(u_now, np.float32)
    true_now = np.asarray(true_now, np.float32)
    true_next = np.asarray(true_next, np.float32)
    targets = np.empty((pos.shape[0], 6), np.float32)
    targets[:, 0:3] = step_velocity(pos, true_next[:, 0:3]) - u_now[:, 0:3]
    targets[:, 3:6] = step_angular(quat, true_next[:, 3:7]) - u_now[:, 3:6]
    d = pos - true_now[:, 0:3]
    drift = np.sqrt((d * d).sum(-1)).astype(np.float32)
    return targets, drift


def stop_targets(targets, u_now, at_rest):
    """`--rest-targets stop`: a body at rest in truth gets no velocity (target -u) rather than its way back."""
    out = np.array(targets, np.float32, copy=True)
    out[at_rest] = -np.asarray(u_now, np.float32)[at_rest]
    return out


def item_weights(moving, drift, radius, at_rest, drift_limit: float, rest_weight: float):
    """The moving bodies' loss weights (Finetune.swift's loop over the batch): a body further than drift_limit x
    max(radius, 0.01) from its true pose is left out (weight 0, no longer moving); one at rest in truth (asleep at the
    next row) weighs rest_weight; the others 1.

    moving [n] (the graph's), drift [n] (m), radius [n] (constants' radius, column 12), at_rest [n] bool.
    Returns (weights [n] float32, moving [n] float32 with the left-out bodies cleared, counts dict)."""
    moving = np.asarray(moving) > 0
    far = moving & (np.asarray(drift, np.float32) > np.float32(drift_limit) * np.maximum(np.asarray(radius, np.float32),
                                                                                           np.float32(0.01)))
    keep = moving & ~far
    rest = keep & np.asarray(at_rest, bool)
    weights = np.where(rest, np.float32(rest_weight), np.float32(1)) * keep
    counts = {"bodies": int(moving.sum()), "dropped": int(far.sum()), "resting": int(rest.sum())}
    return weights.astype(np.float32), keep.astype(np.float32), counts


def at_rest(flags_next):
    """Asleep in the episode's next row (flags [n], uint32)."""
    return (np.asarray(flags_next).astype(np.uint32) & np.uint32(ASLEEP)) != 0


# ---------------------------------------------------------------------------------------------- losses (torch)

class Scales:
    """The normaliser's groups as tensors on a device (what the penalty unscales with)."""

    def __init__(self, normaliser: dict, device="cpu"):
        t = lambda k: torch.tensor(np.asarray(normaliser[k], np.float32), device=device)
        self.node_mean, self.node_std = t("nodeMean")[0:6], t("nodeStd")[0:6]
        self.edge_mean, self.edge_std = t("edgeMean"), t("edgeStd")
        self.target_mean, self.target_std = t("targetMean"), t("targetStd")


def huber(out, g, weights, delta: float = 1.0):
    """Finetune.swift huberLoss: the weighted Huber loss over the moving bodies' count x 6 (weights [N]: the rest
    weight adds to the loss rather than taking from the others)."""
    a = (out - g.targets).abs()
    h = torch.where(a < delta, 0.5 * a * a, delta * (a - 0.5 * delta))
    return (weights[:, None] * h).sum() / torch.clamp(g.moving.sum() * 6, min=1)


def _cross(a, b):
    ax, ay, az = a[:, 0], a[:, 1], a[:, 2]
    bx, by, bz = b[:, 0], b[:, 1], b[:, 2]
    return torch.stack([ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx], dim=-1)


def penetration(out, g, scales: Scales, tolerance: float = 0.003, dt: float = float(STEP_LENGTH)):
    """Finetune.swift penetration: each contact edge's gap after the predicted step (its separation plus dt times the
    normal relative velocity of the contact points, the receiver's less the sender's for a body pair), and a cost on
    overlap deeper than the step started with beyond `tolerance` (m): squared up to it (in units of it), then linear.
    Weighted by the receiver's moving, over the moving bodies' count.

    out [N,6] scaled (the network's, or g.targets for the true motion); g a features.Graph with scaled nodes, edges."""
    E = g.edges.shape[0]
    if E == 0:
        return out.sum() * 0
    raw = g.edges * scales.edge_std + scales.edge_mean
    sep, n, rr, rs = raw[:, 4], raw[:, 5:8], raw[:, 8:11], raw[:, 11:14]
    is_body = (raw[:, 18] < 0.5).to(out.dtype)
    nxt = g.nodes[:, 0:6] * scales.node_std + scales.node_mean + (out * scales.target_std + scales.target_mean)
    v = nxt[:, 0:3]
    w = nxt[:, 3:6] / g.radii[:, None]
    vr = v[g.receivers] + _cross(w[g.receivers], rr)
    vs = v[g.senders] + _cross(w[g.senders], rs)
    gap = sep + dt * (n * (vr - vs * is_body[:, None])).sum(-1)
    excess = torch.clamp(-gap - torch.clamp(-sep, min=0) - tolerance, min=0) / tolerance
    cost = torch.where(excess < 1, excess * excess, 2 * excess - 1)
    weight = g.moving[g.receivers]
    return (weight * cost).sum() / torch.clamp(g.moving.sum(), min=1)
