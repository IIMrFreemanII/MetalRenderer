"""features.assemble on the torch device: the same graph from tensors that already live there (the Warp rollout's arrays
through `wp.to_torch`), with no read-back of per-body or per-edge data. The same float32 math as features.py, op for op.

The one device-to-host read is a pair of scalars (the edge count and the widest node's incoming count) in one `.tolist()`.
No noise: rollouts never add it.
"""
from __future__ import annotations

import numpy as np
import torch

import features
from features import ASLEEP, DISABLED, EDGE, KINEMATIC, MAX_CONTACTS, NODE, Graph


class Scale:
    """A normaliser's (mean, inv) per group on `device`, as features._scale_arrays makes them (inv = 1 / std in float32)."""

    def __init__(self, normaliser, device):
        self.device = torch.device(device)
        self.groups = {g: (torch.as_tensor(m, dtype=torch.float32, device=self.device),
                           torch.as_tensor(i, dtype=torch.float32, device=self.device))
                       for g, (m, i) in features._scale_arrays(normaliser).items()}

    def __getitem__(self, group):
        return self.groups[group]


def _cross(a, b):
    return torch.stack([a[..., 1] * b[..., 2] - a[..., 2] * b[..., 1],
                        a[..., 2] * b[..., 0] - a[..., 0] * b[..., 2],
                        a[..., 0] * b[..., 1] - a[..., 1] * b[..., 0]], dim=-1)


def _qrot(q, v):
    """Rotates v by quaternion q (xyzw)."""
    u, w = q[..., :3], q[..., 3:4]
    t = 2 * _cross(u, v)
    return v + w * t + _cross(u, t)


def assemble(cat, node_starts, scale=None) -> Graph:
    """features.assemble's graph for `cat` (same keys and meanings; torch tensors on one device). `scale`: a Scale, a
    normaliser dict (built into a Scale here) or None."""
    pos = cat["pos"].to(torch.float32)
    dev = pos.device
    if scale is not None and not isinstance(scale, Scale):
        scale = Scale(scale, dev)
    N = pos.shape[0]
    quat = cat["quat"].to(torch.float32)
    hist = cat["hist"].to(torch.float32)
    flags = cat["flags"].to(torch.int64)
    target = cat["target"].to(torch.float32)
    held = cat["held"].to(torch.bool)
    const = cat["const"].to(torch.float32)
    radius = const[:, 12]
    spin = torch.clamp_min(radius, 0.01)

    moves_flag = (flags & (ASLEEP | DISABLED | KINEMATIC)) == 0
    moving = moves_flag | (held & ((flags & DISABLED) == 0))

    ang = (torch.arange(18, device=dev) % 6) >= 3
    nodes = torch.zeros((N, NODE), dtype=torch.float32, device=dev)
    nodes[:, 0:18] = torch.where(ang[None, :], hist * spin[:, None], hist)
    basis = torch.eye(3, dtype=torch.float32, device=dev)
    nodes[:, 18:21] = _qrot(quat, basis[0].expand(N, 3))
    nodes[:, 21:24] = _qrot(quat, basis[1].expand(N, 3))
    nodes[:, 24:27] = const[:, 0:3]
    nodes[:, 27:30] = const[:, 3:6]
    nodes[:, 30] = const[:, 6]
    nodes[:, 31:34] = const[:, 7:10]
    nodes[:, 34] = const[:, 10]
    nodes[:, 35] = const[:, 11]
    gp = cat["grabpull"].to(torch.float32)
    pull = gp[:, 0:3] - (pos + _qrot(quat, gp[:, 4:7]))
    nodes[:, 36] = held.to(torch.float32)
    nodes[:, 37:40] = torch.where(held[:, None], pull, torch.zeros_like(pull))
    nodes[:, 40] = ((flags & ASLEEP) != 0).to(torch.float32)

    tgt = torch.where((torch.arange(6, device=dev) >= 3)[None, :], target * spin[:, None], target)
    tgt = torch.where(moving[:, None], tgt, torch.zeros_like(tgt))

    # Edges in the pairs' order: slot 0 into A, slot 1 into B (body pairs only).
    A, Bc = cat["pair_a"].to(torch.int64), cat["pair_b"].to(torch.int64)
    pd = cat["pair_data"].to(torch.float32)
    P = A.shape[0]
    is_body = Bc >= 0
    body_i = is_body.to(torch.int64)
    counts = torch.bincount(A, minlength=N) if P else torch.zeros(N, dtype=torch.int64, device=dev)
    if P:
        counts = counts + torch.bincount(torch.where(is_body, Bc, torch.full_like(Bc, N)), minlength=N + 1)[:N]
    top = counts.max() if N else torch.zeros((), dtype=torch.int64, device=dev)
    nbody, widest = torch.stack([body_i.sum(), top]).tolist()   # the one read
    E = P + nbody
    K = max(int(widest), 1)

    sep, normal, pa, pb, count = pd[:, 0], pd[:, 1:4], pd[:, 4:7], pd[:, 7:10], pd[:, 10]
    recv2 = torch.stack([A, torch.where(is_body, Bc, torch.zeros_like(Bc))], 1).reshape(-1)
    send2 = torch.stack([torch.where(is_body, Bc, A), A], 1).reshape(-1)
    static2 = torch.stack([~is_body, torch.zeros_like(is_body)], 1).reshape(-1)

    def two(a, b):
        return torch.stack([a, b], 1).reshape((2 * P,) + tuple(a.shape[1:]))

    rows = _edge_rows(recv2, send2, static2, two(sep, sep), two(normal, -normal), two(pa, pb), two(pb, pa),
                      two(count, count), pos, hist, radius)
    # Slot 0's edge id: its pair's index plus the body pairs before it; slot 1's follows (static pairs' slot 1: a spare row).
    first = torch.arange(P, device=dev) + (torch.cumsum(body_i, 0) - body_i)
    dest = torch.stack([first, torch.where(is_body, first + 1, torch.full_like(first, E))], 1).reshape(-1)
    edges = torch.zeros((E + 1, EDGE), dtype=torch.float32, device=dev)
    edges[dest] = rows
    edges = edges[:E]
    recv = torch.zeros(E + 1, dtype=torch.int64, device=dev)
    send = torch.zeros(E + 1, dtype=torch.int64, device=dev)
    recv[dest] = recv2
    send[dest] = send2
    recv, send = recv[:E], send[:E]

    if scale is not None:
        nodes = (nodes - scale["node"][0]) * scale["node"][1]
        edges = (edges - scale["edge"][0]) * scale["edge"][1]
        tgt = torch.where(moving[:, None], (tgt - scale["target"][0]) * scale["target"][1], torch.zeros_like(tgt))

    order = torch.sort(recv, stable=True).indices
    starts = torch.zeros(N + 1, dtype=torch.int64, device=dev)
    starts[1:] = torch.cumsum(torch.bincount(recv, minlength=N), 0)
    table = torch.full((N, K), E, dtype=torch.int64, device=dev)
    if E:
        recv_sorted = recv[order]
        table[recv_sorted, torch.arange(E, device=dev) - starts[recv_sorted]] = order
    return Graph(nodes=nodes.contiguous(), edges=edges.contiguous(), senders=send, receivers=recv, incoming_starts=starts,
                 incoming=order, incoming_table=table, targets=tgt.contiguous(), moving=moving.to(torch.float32),
                 graph_of_node=cat["gid"].to(torch.int64), radii=spin,
                 node_starts=torch.as_tensor(node_starts, dtype=torch.int64, device=dev))


def _edge_rows(recv, send, static, sep, normal, pr, ps, count, pos, hist, radius):
    """[M, 19] unscaled edge rows (features._edge_rows)."""
    xr = pos[recv]
    rr = pr - xr
    relative = -(hist[recv, 0:3] + _cross(hist[recv, 3:6], rr))
    xs = pos[send]
    rs = ps - xs
    d = xs - xr
    other = hist[send, 0:3] + _cross(hist[send, 3:6], rs)
    relative = relative + torch.where(static[:, None], torch.zeros_like(other), other)
    live = ~static
    zero3 = torch.zeros_like(d)
    length = torch.sqrt((d * d).sum(-1))
    denom = torch.clamp_min(radius[recv] + radius[send], 1e-4)
    cols = [torch.where(live[:, None], d, zero3),
            torch.where(live, length / denom, torch.zeros_like(length))[:, None],
            sep[:, None], normal, rr, torch.where(live[:, None], rs, zero3),
            (count * np.float32(1.0 / MAX_CONTACTS))[:, None], relative, static.to(torch.float32)[:, None]]
    return torch.cat(cols, dim=1)
