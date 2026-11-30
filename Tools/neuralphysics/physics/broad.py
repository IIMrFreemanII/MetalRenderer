"""The broad phase, links and waking (Physics.metal physicsClear/Insert/Pairs/Link; PhysicsCPU+Broad.swift).

The grid is one hash over every world, keyed by (world, cell), built by count, scan and write (each bucket's bodies in
a run; their order inside it doesn't matter: partners are kept by the total order (d², id)). Each body keeps the
statics it meets, then its nearest 16 bodies of its world. Codes and links are world-local (physics/__init__.py).
"""
import warp as wp

from .wmath import (ANCHORED, ASLEEP, cross3, DISABLED, GYRATION, KINEMATIC, MODULE_OPTIONS, NONE, PAIRS, STATIC,
                    distance2, inv_inertia, kinematic, moves, xyz)

wp.set_module_options(MODULE_OPTIONS)

PLANE_KIND = wp.constant(wp.uint32(4))
vec16f = wp.types.vector(length=16, dtype=wp.float32)
vec16u = wp.types.vector(length=16, dtype=wp.uint32)


@wp.func
def reach(pos: wp.vec4, vel: wp.vec4, inv: wp.vec4, grid: wp.vec4, sleep: wp.vec4) -> float:
    """physReach: radius + how far it may go at up to the cell speed + the margin."""
    return inv[3] + wp.min(wp.length(xyz(vel)), sleep[3]) * grid[3] + grid[1]


@wp.func
def cell_of(x: wp.vec3, size: float) -> wp.vec3i:
    return wp.vec3i(int(wp.floor(x[0] / size)), int(wp.floor(x[1] / size)), int(wp.floor(x[2] / size)))


@wp.func
def bucket_hash(c: wp.vec3i, world: int, buckets: int) -> int:
    h = (wp.uint32(c[0]) * wp.uint32(73856093)) ^ (wp.uint32(c[1]) * wp.uint32(19349663)) \
        ^ (wp.uint32(c[2]) * wp.uint32(83492791)) ^ (wp.uint32(world) * wp.uint32(2654435761))
    return int(h & wp.uint32(buckets - 1))


@wp.kernel
def bucket_bodies_count(pos: wp.array(dtype=wp.vec4), info: wp.array(dtype=wp.vec4ui),
                        world_of: wp.array(dtype=wp.int32), grid: wp.array(dtype=wp.vec4), buckets: int,
                        body_bucket: wp.array(dtype=wp.int32), bucket_count: wp.array(dtype=wp.int32)):
    i = wp.tid()
    if (info[i][1] & DISABLED) != wp.uint32(0):   # in no cell: nothing finds it
        body_bucket[i] = -1
        return
    w = world_of[i]
    h = bucket_hash(cell_of(xyz(pos[i]), grid[w][0]), w, buckets)
    body_bucket[i] = h
    wp.atomic_add(bucket_count, h, 1)


@wp.kernel
def bucket_bodies_fill(body_bucket: wp.array(dtype=wp.int32), bucket_start: wp.array(dtype=wp.int32),
                       bucket_fill: wp.array(dtype=wp.int32), bucket_bodies: wp.array(dtype=wp.int32)):
    i = wp.tid()
    h = body_bucket[i]
    if h < 0:
        return
    slot = wp.atomic_add(bucket_fill, h, 1)
    bucket_bodies[bucket_start[h] + slot] = i


@wp.func
def _up(q: wp.vec4) -> wp.vec3:
    """quatRotate(q, (0, 1, 0)), as EngineCore writes it."""
    u = xyz(q)
    v = wp.vec3(0.0, 1.0, 0.0)
    t = 2.0 * cross3(u, v)
    return v + q[3] * t + cross3(u, t)


@wp.func
def keep_nearest(d2s_in: vec16f, ids_in: vec16u, count: int, d2: float, id: wp.uint32):
    """physKeepNearest: into the sorted (d², id) list, the nearest 16. Returns the list and its count."""
    d2s = vec16f(d2s_in)
    ids = vec16u(ids_in)
    if count == PAIRS:
        if not (d2 < d2s[count - 1] or (d2 == d2s[count - 1] and id < ids[count - 1])):
            return d2s, ids, count
    at = count
    while at > 0 and (d2 < d2s[at - 1] or (d2 == d2s[at - 1] and id < ids[at - 1])):
        at -= 1
    if at > 0 and d2s[at - 1] == d2 and ids[at - 1] == id:   # met through two cells of the same bucket
        return d2s, ids, count
    k = wp.min(count, PAIRS - 1)
    while k > at:
        d2s[k] = d2s[k - 1]
        ids[k] = ids[k - 1]
        k -= 1
    d2s[at] = d2
    ids[at] = id
    return d2s, ids, wp.min(count + 1, PAIRS)


@wp.kernel
def find_pairs(pos: wp.array(dtype=wp.vec4), vel: wp.array(dtype=wp.vec4), inv: wp.array(dtype=wp.vec4),
               info: wp.array(dtype=wp.vec4ui), world_of: wp.array(dtype=wp.int32),
               body_first: wp.array(dtype=wp.int32),
               s_pos: wp.array(dtype=wp.vec4), s_rot: wp.array(dtype=wp.vec4), s_info: wp.array(dtype=wp.vec4ui),
               static_first: wp.array(dtype=wp.int32), static_count: wp.array(dtype=wp.int32),
               static_lo: wp.array(dtype=wp.vec3), static_hi: wp.array(dtype=wp.vec3),
               shape_info: wp.array(dtype=wp.vec4ui),
               grid: wp.array(dtype=wp.vec4), sleep: wp.array(dtype=wp.vec4), buckets: int,
               bucket_start: wp.array(dtype=wp.int32), bucket_count: wp.array(dtype=wp.int32),
               bucket_bodies: wp.array(dtype=wp.int32),
               pair_count: wp.array(dtype=wp.uint32), pair_partner: wp.array(dtype=wp.uint32),
               pair_contacts: wp.array(dtype=wp.uint32), pair_link: wp.array(dtype=wp.uint32),
               pair_pad: wp.array(dtype=wp.uint32)):
    i = wp.tid()
    b_info = info[i]
    if (b_info[1] & DISABLED) != wp.uint32(0):
        pair_count[i] = wp.uint32(0)
        return
    w = world_of[i]
    first = body_first[w]
    il = wp.uint32(i - first)
    x = xyz(pos[i])
    gw = grid[w]
    sw = sleep[w]
    r = reach(pos[i], vel[i], inv[i], gw, sw)
    d2s = vec16f()
    ids = vec16u()
    count = int(0)
    # The statics it meets, before every body (at -1; physStaticPartners).
    if (b_info[1] & KINEMATIC) == wp.uint32(0):
        sf = static_first[w]
        for s in range(static_count[w]):
            g = sf + s
            touches = bool(False)
            if shape_info[int(s_info[g][0])][0] == PLANE_KIND:
                touches = wp.dot(x - xyz(s_pos[g]), _up(s_rot[g])) < r
            else:
                nearest = wp.vec3(wp.clamp(x[0], static_lo[g][0], static_hi[g][0]),
                                  wp.clamp(x[1], static_lo[g][1], static_hi[g][1]),
                                  wp.clamp(x[2], static_lo[g][2], static_hi[g][2]))
                dd = x - nearest
                touches = wp.dot(dd, dd) < r * r
            if touches:
                d2s, ids, count = keep_nearest(d2s, ids, count, -1.0, wp.uint32(s) | STATIC)
    c = cell_of(x, gw[0])
    held_b = (b_info[1] & ANCHORED) != wp.uint32(0) and pos[i][3] == 0.0
    for dz in range(-1, 2):
        for dy in range(-1, 2):
            for dx in range(-1, 2):
                h = bucket_hash(wp.vec3i(c[0] + dx, c[1] + dy, c[2] + dz), w, buckets)
                start = bucket_start[h]
                for t in range(bucket_count[h]):
                    j = bucket_bodies[start + t]
                    if j == i or world_of[j] != w:
                        continue
                    o_info = info[j]
                    jl = wp.uint32(j - first)
                    if b_info[3] == jl + wp.uint32(1) or o_info[3] == il + wp.uint32(1):   # joined
                        continue
                    if (b_info[1] & o_info[1] & KINEMATIC) != wp.uint32(0):
                        continue
                    held_o = (o_info[1] & ANCHORED) != wp.uint32(0) and pos[j][3] == 0.0
                    if held_b and held_o:
                        continue
                    rr = r + reach(pos[j], vel[j], inv[j], gw, sw)
                    d2 = distance2(xyz(pos[j]), x)
                    if not (d2 < rr * rr):
                        continue
                    d2s, ids, count = keep_nearest(d2s, ids, count, d2, jl)
    pair_count[i] = wp.uint32(count)
    for k in range(count):
        e = i * PAIRS + k
        pair_partner[e] = ids[k]
        pair_contacts[e] = wp.uint32(0)
        pair_link[e] = wp.uint32(0)
        pair_pad[e] = wp.uint32(0)


@wp.func
def stirs(pos: wp.vec4, vel: wp.vec4, ang: wp.vec4, rot: wp.vec4, inv: wp.vec4, info: wp.vec4ui,
          rolling: wp.vec4) -> bool:
    """physStirs: body o moves fast enough to wake what it touches."""
    if kinematic(info):
        return wp.length(xyz(vel)) > rolling[2] or wp.length(xyz(ang)) * GYRATION > rolling[3]
    if not moves(pos, info):
        return False
    if wp.length(xyz(vel)) > rolling[2]:
        return True
    rate = wp.length(xyz(ang))
    if not (rate > 1e-9):
        return False
    k = xyz(ang) / rate
    tw = wp.dot(k, inv_inertia(rot, xyz(inv), k))
    return tw > 0.0 and rate * wp.min(wp.sqrt(pos[3] / tw), GYRATION) > rolling[3]


@wp.kernel
def link(pos: wp.array(dtype=wp.vec4), rot: wp.array(dtype=wp.vec4), vel: wp.array(dtype=wp.vec4),
         ang: wp.array(dtype=wp.vec4), inv: wp.array(dtype=wp.vec4), info: wp.array(dtype=wp.vec4ui),
         world_of: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32), rolling: wp.array(dtype=wp.vec4),
         pair_count: wp.array(dtype=wp.uint32), pair_partner: wp.array(dtype=wp.uint32),
         pair_link: wp.array(dtype=wp.uint32), wake: wp.array(dtype=wp.uint32)):
    """physLink (not one-sided): each entry's owner's entry (`link`, world-local), and whether the body wakes."""
    i = wp.tid()
    w = world_of[i]
    first = body_first[w]
    il = wp.uint32(i - first)
    asleep = (info[i][1] & ASLEEP) != wp.uint32(0)
    wakes = bool(False)
    for n in range(int(pair_count[i])):
        g = i * PAIRS + n
        el = wp.uint32((i - first) * PAIRS + n)
        partner = pair_partner[g]
        if asleep and not wakes and (partner & STATIC) == wp.uint32(0):
            o = first + int(partner)
            wakes = stirs(pos[o], vel[o], ang[o], rot[o], inv[o], info[o], rolling[w])
        if (partner & STATIC) != wp.uint32(0):
            pair_link[g] = el
            continue
        o = first + int(partner)
        lk = wp.uint32(NONE)
        for m in range(int(pair_count[o])):
            if pair_partner[o * PAIRS + m] == il:
                if partner > il:
                    lk = el
                else:
                    lk = partner * wp.uint32(PAIRS) + wp.uint32(m)
                break
        pair_link[g] = lk
    if wakes:
        wake[i] = wp.uint32(1)
    else:
        wake[i] = wp.uint32(0)


def broad_phase(batch) -> None:
    """The grid, every body's partners, the links and who wakes (into batch.wake)."""
    n = batch.counts["bodies"]
    if n == 0:
        return
    dev = batch.device
    b = batch.b
    batch.bucket_count.zero_()
    batch.bucket_fill.zero_()
    wp.launch(bucket_bodies_count, dim=n, device=dev,
              inputs=[b["pos"], b["info"], batch.world_of_body, batch.grid, batch.buckets, batch.body_bucket,
                      batch.bucket_count])
    wp.utils.array_scan(batch.bucket_count, batch.bucket_start, inclusive=False)
    wp.launch(bucket_bodies_fill, dim=n, device=dev,
              inputs=[batch.body_bucket, batch.bucket_start, batch.bucket_fill, batch.bucket_bodies])
    s = batch.s
    wp.launch(find_pairs, dim=n, device=dev,
              inputs=[b["pos"], b["vel"], b["inv"], b["info"], batch.world_of_body, batch.body_first,
                      s["pos"], s["rot"], s["info"], batch.static_first, batch.static_count, batch.static_lo,
                      batch.static_hi, batch.shape_info, batch.grid, batch.sleep, batch.buckets, batch.bucket_start,
                      batch.bucket_count, batch.bucket_bodies, batch.pair_count, batch.pair_partner,
                      batch.pair_contacts, batch.pair_link, batch.pair_pad])
    wp.launch(link, dim=n, device=dev,
              inputs=[b["pos"], b["rot"], b["vel"], b["ang"], b["inv"], b["info"], batch.world_of_body,
                      batch.body_first, batch.rolling, batch.pair_count, batch.pair_partner, batch.pair_link,
                      batch.wake])
