"""The surrogate's graphs from an episode's rows and a step's contacts: a batched, vectorised port of
Sources/NeuralPhysics/GraphWriter.swift (with Features.swift's `FeatureBuilder.graph` semantics).

Layouts (FeatureLayout): node 41, edge 19, target 6.
  node: 0-17 step velocity and angular velocity now and 2 steps before (angular times the body's spin radius),
        18-23 rotation's first two matrix columns, 24-26 kind one-hot, 27-29 extents, 30 log mass, 31-33 log moments,
        34 friction, 35 restitution, 36 held, 37-39 the grab's pull, 40 asleep.
  edge (from its receiver's view): 0-2 sender's centre less the receiver's, 3 its length over the radii, 4 separation,
        5-7 normal into the receiver, 8-10 contact point from the receiver's centre, 11-13 from the sender's, 14
        contacts over the most, 15-17 the sender's contact point's velocity less the receiver's, 18 static.
Edges are in the pairs' order: two per body pair (into A, then into B), one per static pair.

Python loops over items only (to slice each item's rows); everything per body and per edge is numpy over flat arrays.
`rows`, `contacts` and `constants` are mappings from a key (a seed) to data.Episode, data.Contacts and the
constants array [B,16]; an item is (key, step).
"""
from __future__ import annotations

from dataclasses import dataclass

import numpy as np
import torch

NODE, EDGE, TARGET = 41, 19, 6
MAX_CONTACTS = 4
ASLEEP, KINEMATIC, DISABLED = 1, 2, 4
_THIRD = np.float32(np.sqrt(np.float32(1.0 / 3.0)))


@dataclass
class Noise:
    """Velocity noise (GNS): a random walk over the history, `linear` m/s and `angular` rad/s at its newest entry."""
    linear: float
    angular: float


@dataclass
class Graph:
    nodes: torch.Tensor            # [N, 41] float32
    edges: torch.Tensor            # [E, 19] float32
    senders: torch.Tensor          # [E] int64
    receivers: torch.Tensor        # [E] int64
    incoming_starts: torch.Tensor  # [N+1] int64: node n's incoming edges are incoming[starts[n]:starts[n+1]]
    incoming: torch.Tensor         # [E] int64: the edge ids sorted by receiver, each node's in the edges' order
    incoming_table: torch.Tensor   # [N, K] int64: node n's incoming edge ids in that order, padded with E (a zero row)
    targets: torch.Tensor          # [N, 6] float32 (scaled when `scale` is given; 0 where not moving)
    moving: torch.Tensor           # [N] float32: 1 where the body moves this step (its target counts)
    graph_of_node: torch.Tensor    # [N] int64
    radii: torch.Tensor            # [N] float32: spin radius (max(radius, 0.01))
    node_starts: torch.Tensor      # [G+1] int64

    def to(self, device):
        return Graph(**{k: v.to(device, non_blocking=True) for k, v in self.__dict__.items()})

    def pin_memory(self):
        """(torch's DataLoader calls this with pin_memory=True: page-locked, so `to` copies asynchronously.)"""
        return Graph(**{k: v.pin_memory() for k, v in self.__dict__.items()})


def _scale_arrays(scale):
    """(mean, inv) float32 per group from a normaliser dict; inv = 1 / std as GraphWriter.Scale."""
    out = {}
    for group in ("node", "edge", "target"):
        mean = np.asarray(scale[f"{group}Mean"], np.float32)
        std = np.asarray(scale[f"{group}Std"], np.float32)
        out[group] = (mean, (np.float32(1) / std).astype(np.float32))
    return out


def _qrot(q, v):
    """Rotates v by quaternion q (xyzw), both [...,3]/[...,4] float32."""
    u, w = q[..., :3], q[..., 3:4]
    t = np.float32(2) * np.cross(u, v)
    return (v + w * t + np.cross(u, t)).astype(np.float32)


def _edge_rows(recv, send, static, sep, normal, pr, ps, count, pos, hist, radius):
    """[M, 19] unscaled edge rows for edges (receiver, sender) in global node indices."""
    xr = pos[recv]
    rr = pr - xr
    relative = -(hist[recv, 0:3] + np.cross(hist[recv, 3:6], rr))
    xs = pos[send]
    rs = ps - xs
    d = xs - xr
    relative = relative + np.where(static[:, None], 0, hist[send, 0:3] + np.cross(hist[send, 3:6], rs))
    out = np.zeros((recv.shape[0], EDGE), np.float32)
    live = ~static
    out[:, 0:3] = np.where(live[:, None], d, 0)
    length = np.sqrt((d * d).sum(-1))
    out[:, 3] = np.where(live, length / np.maximum(radius[recv] + radius[send], np.float32(1e-4)), 0)
    out[:, 4] = sep
    out[:, 5:8] = normal
    out[:, 8:11] = rr
    out[:, 11:14] = np.where(live[:, None], rs, 0)
    out[:, 14] = count * np.float32(1.0 / MAX_CONTACTS)
    out[:, 15:18] = relative
    out[:, 18] = static.astype(np.float32)
    return out


def build_graphs(rows, contacts, constants, items, scale=None, noise=None, rng=None) -> Graph:
    """The batch of the items' graphs, concatenated (GraphBatch.concat's index shifts).

    scale: a normaliser dict (nodeMean, nodeStd, ...) or None for unscaled values (what `fit_normaliser` reads).
    noise: a Noise (or None). rng: numpy Generator for it. The draws are not MLX's/SplitMix64's bits: the same
    distribution and place. Each moving body (by its flags; not the held one's pull) gets, oldest history entry first,
    3 more steps of a walk: walk += N(0, linear/sqrt(3)) and turn += N(0, angular/sqrt(3)), added to that entry and
    every newer one, and the final walk and turn taken from the targets. (Applied to the history before the angular
    parts' spin-radius scaling; the edges' velocities use the noisy history too.)
    """
    parts = {k: [] for k in ("pos", "quat", "hist", "flags", "target", "grabpull", "held", "const", "gid", "pair_a",
                             "pair_b", "pair_data")}
    node_starts = [0]
    base = 0
    for g, (key, t) in enumerate(items):
        ep, ct, cs = rows[key], contacts[key], constants[key]
        B = ep.bodies
        state = np.asarray(ep.state[t])
        u, step_targets = ep.motion
        idx = np.maximum(t - np.arange(3), 0)
        hist = np.ascontiguousarray(np.asarray(u[idx]).transpose(1, 0, 2).reshape(B, 18))
        grab = np.asarray(ep.grab[t])
        held = np.zeros(B, bool)
        if grab[3] > 0:
            held[int(grab[7])] = True
        parts["pos"].append(state[:, 0:3])
        parts["quat"].append(state[:, 3:7])
        parts["hist"].append(hist)
        parts["flags"].append(np.asarray(ct.flags[t]))
        parts["target"].append(np.asarray(step_targets[t]) if t < step_targets.shape[0] else np.zeros((B, 6), np.float32))
        parts["held"].append(held)
        parts["const"].append(np.asarray(cs)[:B])
        parts["grabpull"].append(np.broadcast_to(grab[None, 0:7], (B, 7)))
        parts["gid"].append(np.full(B, g, np.int64))
        lo, hi = int(ct.pair_starts[t]), int(ct.pair_starts[t + 1])
        parts["pair_a"].append(np.asarray(ct.pair_bodies[lo:hi, 0]).astype(np.int64) + base)
        pb = np.asarray(ct.pair_bodies[lo:hi, 1]).astype(np.int64)
        parts["pair_b"].append(np.where(pb >= 0, pb + base, pb))
        parts["pair_data"].append(np.asarray(ct.pair_data[lo:hi]))
        base += B
        node_starts.append(base)
    cat = {k: np.concatenate(v) if v else np.zeros(0) for k, v in parts.items()}
    return assemble(cat, node_starts, scale, noise, rng)


def assemble(cat, node_starts, scale=None, noise=None, rng=None) -> Graph:
    """The graph of concatenated per-item arrays (build_graphs' gather loop's output; also the physics port's rollout's).

    cat: pos [N,3], quat [N,4], hist [N,18] (newest step first), flags [N], target [N,6], held [N] bool, const [N,16],
    grabpull [N,7] (target xyz, held, anchor xyz), gid [N], pair_a/pair_b [P] (global node indices; B negative for a
    static pair), pair_data [P,11]. node_starts: [G+1] node offsets of the items.
    """
    sc = _scale_arrays(scale) if scale is not None else None
    if noise is not None and rng is None:
        rng = np.random.default_rng()
    N = int(node_starts[-1])
    pos, quat = cat["pos"].astype(np.float32), cat["quat"].astype(np.float32)
    hist, flags, target = cat["hist"].astype(np.float32).copy(), cat["flags"], cat["target"].astype(np.float32).copy()
    held, const = cat["held"], cat["const"].astype(np.float32)
    radius = const[:, 12]
    spin = np.maximum(radius, np.float32(0.01))

    asleep_or_off = (flags & (ASLEEP | DISABLED | KINEMATIC)) != 0
    moves_flag = ~asleep_or_off
    moving = moves_flag | (held & ((flags & DISABLED) == 0))

    if noise is not None:
        idx = np.nonzero(moves_flag)[0]
        m = idx.shape[0]
        # draws [M, step k=2,1,0 (oldest first), linear/angular, 3]
        z = rng.standard_normal((m, 3, 2, 3)).astype(np.float32)
        z[:, :, 0] *= np.float32(noise.linear) * _THIRD
        z[:, :, 1] *= np.float32(noise.angular) * _THIRD
        walks = np.cumsum(z, axis=1)  # after the k-th oldest-first draw
        for order, k in enumerate((2, 1, 0)):
            hist[idx, 6 * k:6 * k + 3] += walks[:, order, 0]
            hist[idx, 6 * k + 3:6 * k + 6] += walks[:, order, 1]
        target[idx, 0:3] -= walks[:, 2, 0]
        target[idx, 3:6] -= walks[:, 2, 1]

    nodes = np.zeros((N, NODE), np.float32)
    ang = (np.arange(18) % 6) >= 3
    nodes[:, 0:18] = np.where(ang[None, :], hist * spin[:, None], hist)
    ex = _qrot(quat, np.broadcast_to(np.array([1, 0, 0], np.float32), (N, 3)))
    ey = _qrot(quat, np.broadcast_to(np.array([0, 1, 0], np.float32), (N, 3)))
    nodes[:, 18:21], nodes[:, 21:24] = ex, ey
    nodes[:, 24:27] = const[:, 0:3]
    nodes[:, 27:30] = const[:, 3:6]
    nodes[:, 30] = const[:, 6]
    nodes[:, 31:34] = const[:, 7:10]
    nodes[:, 34] = const[:, 10]
    nodes[:, 35] = const[:, 11]
    h = np.nonzero(held)[0]
    if h.shape[0]:
        gp = cat["grabpull"][h].astype(np.float32)  # target xyz, held, anchor xyz
        pull = gp[:, 0:3] - (pos[h] + _qrot(quat[h], gp[:, 4:7]))
        nodes[h, 36] = 1
        nodes[h, 37:40] = pull
    nodes[:, 40] = ((flags & ASLEEP) != 0).astype(np.float32)

    tgt = np.where((np.arange(6) >= 3)[None, :], target * spin[:, None], target).astype(np.float32)
    tgt = np.where(moving[:, None], tgt, np.float32(0))

    # Edges in the pairs' order: slot 0 into A, slot 1 into B (body pairs only).
    A, Bc, pd = cat["pair_a"], cat["pair_b"], cat["pair_data"].astype(np.float32)
    P = A.shape[0]
    is_body = Bc >= 0
    sep, normal, pa, pb, count = pd[:, 0], pd[:, 1:4], pd[:, 4:7], pd[:, 7:10], pd[:, 10]
    recv = np.stack([A, np.where(is_body, Bc, 0)], 1)
    send = np.stack([np.where(is_body, Bc, A), A], 1)
    static = np.stack([~is_body, np.zeros(P, bool)], 1)
    keep = np.stack([np.ones(P, bool), is_body], 1).reshape(-1)

    def two(a, b):
        return np.stack([a, b], 1).reshape((2 * P,) + a.shape[1:])[keep]

    recv, send, static = recv.reshape(-1)[keep], send.reshape(-1)[keep], static.reshape(-1)[keep]
    edges = _edge_rows(recv, send, static, two(sep, sep), two(normal, -normal), two(pa, pb), two(pb, pa), two(count, count),
                       pos, hist, radius)
    E = recv.shape[0]

    if sc is not None:
        nodes = (nodes - sc["node"][0]) * sc["node"][1]
        edges = (edges - sc["edge"][0]) * sc["edge"][1]
        tgt = np.where(moving[:, None], (tgt - sc["target"][0]) * sc["target"][1], np.float32(0))

    order = np.argsort(recv, kind="stable")
    starts = np.zeros(N + 1, np.int64)
    starts[1:] = np.cumsum(np.bincount(recv, minlength=N))
    # The padded table the model sums each node's incoming edges over (model.segment_sum_table), made here on the
    # worker once per batch: the model then needs no count of the widest node, which would read the GPU back.
    counts = starts[1:] - starts[:-1]
    K = max(int(counts.max()) if N else 0, 1)
    table = np.full((N, K), E, np.int64)
    if E:
        recv_sorted = recv[order]
        table[recv_sorted, np.arange(E) - starts[recv_sorted]] = order
    f32 = lambda a: torch.from_numpy(np.ascontiguousarray(a, dtype=np.float32))
    i64 = lambda a: torch.from_numpy(np.ascontiguousarray(a, dtype=np.int64))
    return Graph(nodes=f32(nodes), edges=f32(edges), senders=i64(send), receivers=i64(recv), incoming_starts=i64(starts),
                 incoming=i64(order), incoming_table=i64(table), targets=f32(tgt), moving=f32(moving), graph_of_node=i64(cat["gid"]),
                 radii=f32(spin), node_starts=i64(node_starts))
