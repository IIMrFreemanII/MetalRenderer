"""What a network's step reads (Sources/NeuralPhysics/Contacts.swift, StepContacts.collect), batched over worlds: each
owned pair with contacts, its deepest contact, collected after the step's start (Stepper.begin). Count, scan, write
(no atomics): the pairs come in the CPU loop's order, world by world, body by body, slot by slot."""
from dataclasses import dataclass

import numpy as np
import warp as wp

from .wmath import MODULE_OPTIONS, PAIRS, STATIC, qrot, xyz

wp.set_module_options(MODULE_OPTIONS)

WIDTH = 11   # StepContacts.pairWidth: separation, normal xyz, A's point xyz, B's point xyz, the contact count


@wp.kernel
def flag_entries(world_of_body: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32),
                 pair_count: wp.array(dtype=wp.uint32), pair_link: wp.array(dtype=wp.uint32),
                 pair_contacts: wp.array(dtype=wp.uint32), flag: wp.array(dtype=wp.int32)):
    e = wp.tid()
    i = e // PAIRS
    slot = e - i * PAIRS
    w = world_of_body[i]
    local = e - body_first[w] * PAIRS
    f = int(0)
    if wp.uint32(slot) < pair_count[i] and pair_link[e] == wp.uint32(local) and pair_contacts[e] > wp.uint32(0):
        f = 1
    flag[e] = f


@wp.kernel
def write_pairs(world_of_body: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32),
                static_first: wp.array(dtype=wp.int32), flag: wp.array(dtype=wp.int32),
                at: wp.array(dtype=wp.int32), pair_partner: wp.array(dtype=wp.uint32),
                pair_contacts: wp.array(dtype=wp.uint32), c_normal: wp.array(dtype=wp.vec4),
                c_anchor_a: wp.array(dtype=wp.vec4), c_anchor_b: wp.array(dtype=wp.vec4),
                pos: wp.array(dtype=wp.vec4), rot: wp.array(dtype=wp.vec4),
                spos: wp.array(dtype=wp.vec4), srot: wp.array(dtype=wp.vec4),
                pair_bodies: wp.array(dtype=wp.vec2i), pair_data: wp.array(dtype=float)):
    e = wp.tid()
    if flag[e] == 0:
        return
    p = at[e] - 1
    i = e // PAIRS
    w = world_of_body[i]
    code = pair_partner[e]
    count = int(pair_contacts[e])
    deepest = int(0)
    for k in range(1, count):
        if c_normal[e * 4 + k][3] < c_normal[e * 4 + deepest][3]:
            deepest = k
    cn = c_normal[e * 4 + deepest]
    ca = c_anchor_a[e * 4 + deepest]
    cb = c_anchor_b[e * 4 + deepest]
    is_static = (code & STATIC) != wp.uint32(0)
    other = int(code & ~STATIC)
    brot = wp.vec4(0.0, 0.0, 0.0, 1.0)
    bpos = wp.vec4(0.0, 0.0, 0.0, 0.0)
    b_local = int(0)
    if is_static:
        j = static_first[w] + other
        brot = srot[j]
        bpos = spos[j]
        b_local = -1 - other
    else:
        j = body_first[w] + other
        brot = rot[j]
        bpos = pos[j]
        b_local = other
    n = xyz(cn)
    ra = qrot(rot[i], xyz(ca)) - n * ca[3]
    rb = qrot(brot, xyz(cb)) + n * cb[3]
    pa = xyz(pos[i]) + ra
    pb = xyz(bpos) + rb
    pair_bodies[p] = wp.vec2i(i - body_first[w], b_local)
    o = p * 11
    pair_data[o] = cn[3]
    pair_data[o + 1] = cn[0]
    pair_data[o + 2] = cn[1]
    pair_data[o + 3] = cn[2]
    pair_data[o + 4] = pa[0]
    pair_data[o + 5] = pa[1]
    pair_data[o + 6] = pa[2]
    pair_data[o + 7] = pb[0]
    pair_data[o + 8] = pb[1]
    pair_data[o + 9] = pb[2]
    pair_data[o + 10] = float(count)


@wp.kernel
def world_starts(body_first: wp.array(dtype=wp.int32), body_count: wp.array(dtype=wp.int32),
                 flag: wp.array(dtype=wp.int32), at: wp.array(dtype=wp.int32), total: int,
                 starts: wp.array(dtype=wp.int32)):
    w = wp.tid()
    W = body_first.shape[0]
    if w == W:
        starts[w] = total
        return
    # a world with no bodies takes the next world's start (or the total)
    s = int(total)
    x = int(w)
    found = int(0)
    while x < W and found == 0:
        if body_count[x] > 0:
            e = body_first[x] * PAIRS
            s = at[e] - flag[e]
            found = 1
        x += 1
    starts[w] = s


@wp.kernel
def copy_flags(info: wp.array(dtype=wp.vec4ui), out: wp.array(dtype=wp.uint32)):
    i = wp.tid()
    out[i] = info[i][1]


@dataclass
class Collected:
    count: int
    pair_starts: wp.array
    pair_bodies: wp.array
    pair_data: wp.array
    flags: wp.array


class _Buffers:
    pass


def _buffers(batch, need: int) -> _Buffers:
    buf = getattr(batch, "_contacts", None)
    dev = batch.device
    if buf is None:
        buf = _Buffers()
        n = batch.counts["bodies"]
        e = max(n * PAIRS, 1)
        buf.flag = wp.zeros(e, dtype=wp.int32, device=dev)
        buf.at = wp.zeros(e, dtype=wp.int32, device=dev)
        buf.starts = wp.zeros(batch.counts["worlds"] + 1, dtype=wp.int32, device=dev)
        buf.flags = wp.zeros(max(n, 1), dtype=wp.uint32, device=dev)
        buf.cap = 0
        batch._contacts = buf
    if need > buf.cap or buf.cap == 0:
        cap = 1 << max(int(max(need, 1) - 1).bit_length(), 4)
        buf.cap = cap
        buf.bodies = wp.zeros(cap, dtype=wp.vec2i, device=dev)
        buf.data = wp.zeros(cap * WIDTH, dtype=wp.float32, device=dev)
    return buf


def collect(batch) -> Collected:
    n = batch.counts["bodies"]
    W = batch.counts["worlds"]
    dev = batch.device
    buf = _buffers(batch, 0)
    if n == 0:
        buf.starts.zero_()
        return Collected(0, buf.starts, buf.bodies, buf.data, buf.flags)
    e = n * PAIRS
    wp.launch(flag_entries, dim=e, device=dev, inputs=[batch.world_of_body, batch.body_first, batch.pair_count,
                                                       batch.pair_link, batch.pair_contacts, buf.flag])
    wp.utils.array_scan(buf.flag, buf.at, inclusive=True)
    total = int(buf.at.numpy()[e - 1])
    buf = _buffers(batch, total)
    wp.launch(write_pairs, dim=e, device=dev,
              inputs=[batch.world_of_body, batch.body_first, batch.static_first, buf.flag, buf.at, batch.pair_partner,
                      batch.pair_contacts, batch.c_normal, batch.c_anchor_a, batch.c_anchor_b, batch.b["pos"],
                      batch.b["rot"], batch.s["pos"], batch.s["rot"], buf.bodies, buf.data])
    wp.launch(world_starts, dim=W + 1, device=dev, inputs=[batch.body_first, batch.body_count, buf.flag, buf.at,
                                                           total, buf.starts])
    wp.launch(copy_flags, dim=n, device=dev, inputs=[batch.b["info"], buf.flags])
    return Collected(total, buf.starts, buf.bodies, buf.data, buf.flags)


def to_numpy(c: Collected, batch) -> list:
    """Per world: (pair_bodies int32 [P_w, 2], pair_data float32 [P_w, 11], flags uint32 [B_w])."""
    starts = c.pair_starts.numpy()
    bodies = c.pair_bodies.numpy().reshape(-1, 2)
    data = c.pair_data.numpy().reshape(-1, WIDTH)
    flags = c.flags.numpy()
    bf, bc = batch.host["body_first"], batch.host["body_count"]
    out = []
    for w in range(batch.counts["worlds"]):
        lo, hi = int(starts[w]), int(starts[w + 1])
        out.append((bodies[lo:hi].copy(), data[lo:hi].copy(), flags[bf[w]:bf[w] + bc[w]].copy()))
    return out
