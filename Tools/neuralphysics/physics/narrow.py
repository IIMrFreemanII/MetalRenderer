"""The narrow phase in Warp: PhysicsCPU+Narrow.swift's `narrowEntry` and PhysicsShapes.collide / PhysicsManifold
(Sources/Physics/PhysicsCollide.swift) in five stages (below): the samples' distances a thread each, then each pair's
manifold added up in the samples' order, in a local 4 x 12 matrix (a candidate a row: pointA, pointB, normal,
separation, radiusA, radiusB).

Not ported: the weld branch (no pile has welds) and NarrowMemo (it only gives back what `collide` would find again).
"""
import warp as wp

from . import geometry as geo
from . import solve
from .geometry import Geometry, cross3, qconj, qrot
from .wmath import MODULE_OPTIONS, NONE, PAIRS, PIECE, STATIC, moves, xyz

wp.set_module_options(MODULE_OPTIONS)

REFINE_STEPS = 6   # PhysicsWorld.refineSteps
Manifold = wp.types.matrix(shape=(4, 12), dtype=wp.float32)


# ---------------------------------------------------------------- the manifold


@wp.func
def row3(m: Manifold, i: int, c: int) -> wp.vec3:
    return wp.vec3(m[i, c], m[i, c + 1], m[i, c + 2])


@wp.func
def middle(pa: wp.vec3, pb: wp.vec3, n: wp.vec3, ra: float, rb: float) -> wp.vec3:
    """PhysicsCandidate.middle: where it touches."""
    return (pa - n * ra + pb + n * rb) * 0.5


@wp.func
def row_middle(m: Manifold, i: int) -> wp.vec3:
    return middle(row3(m, i, 0), row3(m, i, 3), row3(m, i, 6), m[i, 10], m[i, 11])


@wp.func
def area(p0: wp.vec3, p1: wp.vec3, p2: wp.vec3, p3: wp.vec3) -> float:
    """Bullet's calcArea4Points (twice the largest area of a quad of these four points, squared)."""
    a = wp.length_sq(cross3(p0 - p1, p2 - p3))
    b = wp.length_sq(cross3(p0 - p2, p1 - p3))
    c = wp.length_sq(cross3(p0 - p3, p1 - p2))
    return wp.max(a, wp.max(b, c))


@wp.func
def set_row(m_in: Manifold, i: int, pa: wp.vec3, pb: wp.vec3, n: wp.vec3, sep: float, ra: float, rb: float) -> Manifold:
    m = Manifold(m_in)
    for k in range(3):
        m[i, k] = pa[k]
        m[i, 3 + k] = pb[k]
        m[i, 6 + k] = n[k]
    m[i, 9] = sep
    m[i, 10] = ra
    m[i, 11] = rb
    return m


# Every loop over the manifold's rows is a fixed range(4) with a guard, never range(count), and a row is chosen by
# comparing a fixed index with it (i == count, i == best), never by indexing with a variable: Warp unrolls the fixed
# loops, so every index is a constant and the matrix can stay in registers. Indexed by a variable, it went to local
# memory, copied at every add. The operations are PhysicsManifold's, in its order.


@wp.func
def add(m_in: Manifold, count: int, nsum: wp.vec3, pa: wp.vec3, pb: wp.vec3, n: wp.vec3, sep: float, ra: float,
        rb: float, merge: float, margin: float):
    """PhysicsManifold.add: returns (manifold, count, normalSum)."""
    m = Manifold(m_in)
    ns = nsum + n * (margin - sep)
    cm = middle(pa, pb, n, ra, rb)
    for i in range(4):   # the first point within merge of the new one: the deeper of the two stays
        if i < count:
            d = row_middle(m, i) - cm
            if wp.length_sq(d) < merge * merge:
                if sep < m[i, 9]:
                    m = set_row(m, i, pa, pb, n, sep, ra, rb)
                return m, count, ns
    if count < 4:
        for i in range(4):
            if i == count:
                m = set_row(m, i, pa, pb, n, sep, ra, rb)
        return m, count + 1, ns
    # Full: the deepest of the five stays; of the others, replace the one whose place the new point covers more.
    deepest = int(-1)
    depth = float(sep)
    for i in range(4):
        if m[i, 9] < depth:
            depth = m[i, 9]
            deepest = i
    m0 = row_middle(m, 0)
    m1 = row_middle(m, 1)
    m2 = row_middle(m, 2)
    m3 = row_middle(m, 3)
    best = int(-1)
    best_area = float(-1.0)
    if deepest >= 0:
        best_area = area(m0, m1, m2, m3)
    for i in range(4):
        if i != deepest:
            a = float(0.0)
            if i == 0:
                a = area(cm, m1, m2, m3)
            elif i == 1:
                a = area(m0, cm, m2, m3)
            elif i == 2:
                a = area(m0, m1, cm, m3)
            else:
                a = area(m0, m1, m2, cm)
            if a > best_area:
                best_area = a
                best = i
    for i in range(4):
        if i == best:
            m = set_row(m, i, pa, pb, n, sep, ra, rb)
    return m, count, ns


@wp.func
def deepest_middle(m: Manifold, count: int) -> wp.vec3:
    """The middle of the deepest point (the first of equals); count > 0."""
    depth = m[0, 9]
    r = row_middle(m, 0)
    for i in range(1, 4):
        if i < count:
            if m[i, 9] < depth:
                depth = m[i, 9]
                r = row_middle(m, i)
    return r


@wp.func
def agree(m_in: Manifold, count: int, nsum: wp.vec3) -> Manifold:
    m = Manifold(m_in)
    l = wp.length(nsum)
    if l > 0.0:
        n = nsum / l
        for i in range(4):
            if i < count:
                if wp.dot(row3(m, i, 6), n) > 0.5:
                    pa = row3(m, i, 0)
                    pb = row3(m, i, 3)
                    sep = wp.dot(pa - pb, n) - m[i, 10] - m[i, 11]
                    m = set_row(m, i, pa, pb, n, sep, m[i, 10], m[i, 11])
    return m


# ---------------------------------------------------------------- collide


@wp.func
def to_body(pos: wp.vec3, rot: wp.vec4, p: wp.vec3) -> wp.vec3:
    return qrot(qconj(rot), p - pos)


@wp.func
def to_world(pos: wp.vec3, rot: wp.vec4, p: wp.vec3) -> wp.vec3:
    return pos + qrot(rot, p)


# ---------------------------------------------------------------- the stages
#
# PhysicsShapes.collide for every pair in stages, so that the costly part (a distance and a gradient per sample, an SDF
# walk for model shapes) runs a thread per sample instead of a thread per pair, where one pair of models kept a launch
# waiting on tens of thousands of distances in a row:
#
#   narrow_pairs     a thread per entry: is it collided, its margin, its partner, its sample slots (A's then B's)
#   (scans of the slots and of the collided entries; narrow_totals; one read-back for both totals)
#   narrow_owners    a thread per entry: its index into each of its slots; the collided entries listed. The stages
#                    after the samples run over that list: a thread per entry left most lanes idle (16 entries a
#                    body, of which a few collide)
#   narrow_samples   a thread per slot: the sample's distance and, if within the margin, the normal
#   (a scan of the hits) narrow_hits: the hits' slots in order, so the manifold walks only those (1 slot in 20)
#   narrow_manifold  a thread per collided entry: the hits added to the manifold in the samples' order (as collide
#                    adds them); for two flat-sided shapes, where the refine starts
#   narrow_refine    a thread per (collided entry, side): the deepest point of one side's surface inside the other
#   narrow_finish    a thread per collided entry: the refine's points added (side 0, then 1), agree, the contacts
#
# What made it slow, each measured on an L4: the SDF evaluator out of line (each call copied the 1.3 KB Geometry struct
# through local memory: now inline, with one distance and one gradient site a kernel); the manifold indexed by a
# variable (local memory: now fixed loops, registers, 0 spills); fma emulated in float64 (1/64 rate on an L4: now fmaf).
# The operations are collide's, in its order, so the contacts are bit for bit what one thread per pair made.


@wp.struct
class Scratch:
    slots: wp.array(dtype=wp.int32)      # an entry's sample slots (0 if not collided)
    slot_end: wp.array(dtype=wp.int32)   # their inclusive scan
    active: wp.array(dtype=wp.int32)     # 1: collided this time
    active_end: wp.array(dtype=wp.int32) # its inclusive scan
    listed: wp.array(dtype=wp.int32)     # the collided entries, in order (the later stages run over these only)
    totals: wp.array(dtype=wp.int32)     # [slots, collided entries]
    other: wp.array(dtype=wp.int32)      # B: a body's index, or -1 - a static's
    margin: wp.array(dtype=float)
    owner: wp.array(dtype=wp.int32)      # a slot's entry
    hit: wp.array(dtype=wp.int32)        # a slot's sample within the margin
    val: wp.array(dtype=wp.vec4)         # a slot's normal and separation
    hit_end: wp.array(dtype=wp.int32)    # the hits' inclusive scan
    hit_slot: wp.array(dtype=wp.int32)   # the hits' slots, in order (an entry's are together)
    m: wp.array(dtype=Manifold)          # an entry's manifold after its samples
    count: wp.array(dtype=wp.int32)
    nsum: wp.array(dtype=wp.vec3)
    start: wp.array(dtype=wp.vec4)       # where the refine starts; w: 1 if the pair refines
    rp: wp.array(dtype=wp.vec4)          # an (entry, side)'s refined point and separation
    rg: wp.array(dtype=wp.vec4)          # its normal; w: 1 if within the margin


@wp.func
def merge_of(ra: float, rb: float) -> float:
    rbm = float(ra)
    if rb > 0.0:
        rbm = rb
    return 0.05 * wp.min(ra, rbm)


@wp.func
def b_pos(bodies: solve.Bodies, statics: solve.Bodies, o: int) -> wp.vec4:
    if o >= 0:
        return bodies.pos[o]
    return statics.pos[-1 - o]


@wp.func
def b_rot(bodies: solve.Bodies, statics: solve.Bodies, o: int) -> wp.vec4:
    if o >= 0:
        return bodies.rot[o]
    return statics.rot[-1 - o]


@wp.func
def b_info(bodies: solve.Bodies, statics: solve.Bodies, o: int) -> wp.vec4ui:
    if o >= 0:
        return bodies.info[o]
    return statics.info[-1 - o]


@wp.func
def b_radius(bodies: solve.Bodies, statics: solve.Bodies, o: int) -> float:
    if o >= 0:
        return bodies.inv[o][3]
    return statics.inv[-1 - o][3]


@wp.kernel
def narrow_pairs(g: Geometry, bodies: solve.Bodies, statics: solve.Bodies, pairs: solve.Pairs, worlds: solve.Worlds,
                 refresh: int, sc: Scratch):
    e = wp.tid()
    sc.slots[e] = 0
    sc.active[e] = 0
    ig = e // PAIRS
    slot = e - ig * PAIRS
    w = worlds.world_of[ig]
    bf = worlds.body_first[w]
    local = e - bf * PAIRS
    if slot >= int(pairs.count[ig]):
        return
    if pairs.link[e] != wp.uint32(local):
        return
    code = pairs.partner[e]
    is_static = (code & STATIC) != wp.uint32(0)
    j = bf + int(code)
    o = j
    if is_static:
        j = worlds.static_first[w] + int(code & ~STATIC)
        o = -1 - j

    apos4 = bodies.pos[ig]
    ainfo = bodies.info[ig]
    avel = xyz(bodies.vel[ig])
    aang = xyz(bodies.ang[ig])
    ainv = bodies.inv[ig]
    bpos4 = wp.vec4(0.0)
    binfo = wp.vec4ui(wp.uint32(0))
    bvel = wp.vec3(0.0, 0.0, 0.0)
    bang = wp.vec3(0.0, 0.0, 0.0)
    binv = wp.vec4(0.0)
    if is_static:
        bpos4 = statics.pos[j]
        binfo = statics.info[j]
        bvel = xyz(statics.vel[j])
        bang = xyz(statics.ang[j])
        binv = statics.inv[j]
    else:
        bpos4 = bodies.pos[j]
        binfo = bodies.info[j]
        bvel = xyz(bodies.vel[j])
        bang = xyz(bodies.ang[j])
        binv = bodies.inv[j]

    # A refresh: the coloured pairs (with contacts at the step's start) of which a body moves.
    if refresh != 0:
        if pairs.pad[e] == NONE:
            return
        if (not moves(apos4, ainfo)) and (not moves(bpos4, binfo)):
            return

    grid = worlds.grid[w]
    closing = (wp.length(avel) + wp.length(bvel) + wp.length(aang) * ainv[3] + wp.length(bang) * binv[3]) * grid[3]
    sc.margin[e] = grid[1] + closing
    sc.other[e] = o
    sc.active[e] = 1
    sc.slots[e] = int(g.info[int(ainfo[0])][2]) + int(g.info[int(binfo[0])][2])


@wp.kernel
def narrow_totals(sc: Scratch, n: int):
    sc.totals[0] = sc.slot_end[n - 1]
    sc.totals[1] = sc.active_end[n - 1]


@wp.kernel
def narrow_owners(sc: Scratch):
    e = wp.tid()
    if sc.active[e] == 0:
        return
    sc.listed[sc.active_end[e] - 1] = e
    c = sc.slots[e]
    first = sc.slot_end[e] - c
    for k in range(c):
        sc.owner[first + k] = e


@wp.kernel
def narrow_samples(g: Geometry, bodies: solve.Bodies, statics: solve.Bodies, sc: Scratch):
    """A slot's sample (of the sample's shape X) against the other shape Y's distance: A's samples against B, then
    B's against A. One path for both, so the SDF evaluator is in the code once (and gradient's taps once)."""
    s = wp.tid()
    e = sc.owner[s]
    k = s - (sc.slot_end[e] - sc.slots[e])
    sc.hit[s] = 0
    ig = e // PAIRS
    o = sc.other[e]
    margin = sc.margin[e]
    sa = int(bodies.info[ig][0])
    sb = int(b_info(bodies, statics, o)[0])
    ia = g.info[sa]
    na = int(ia[2])
    xpos = xyz(bodies.pos[ig])
    xrot = bodies.rot[ig]
    ypos = xyz(b_pos(bodies, statics, o))
    yrot = b_rot(bodies, statics, o)
    ry = b_radius(bodies, statics, o)
    ys = sb
    index = int(ia[1]) + k
    cull = True
    kb = int(g.info[sb][0])
    if kb == geo.K_PLANE or kb == geo.K_HEIGHTFIELD:   # (A against a plane: every sample)
        cull = False
    if k >= na:   # B's sample against A
        tpos = xpos
        xpos = ypos
        ypos = tpos
        trot = xrot
        xrot = yrot
        yrot = trot
        ry =bodies.inv[ig][3]
        ys = sa
        index = int(g.info[sb][1]) + k - na
        cull = True
    smp = g.samples[index]
    w = to_world(xpos, xrot, xyz(smp))
    sw = smp[3]
    if cull:
        if wp.length_sq(w - ypos) > (ry + sw + margin) * (ry + sw + margin):
            return
    q = to_body(ypos, yrot, w)
    d = geo.distance(g, ys, q) - sw
    if d >= margin:
        return
    n = qrot(yrot, geo.gradient(g, ys, q))
    sc.val[s] = wp.vec4(n[0], n[1], n[2], d)
    sc.hit[s] = 1


@wp.kernel
def narrow_hits(sc: Scratch):
    s = wp.tid()
    if sc.hit[s] != 0:
        sc.hit_slot[sc.hit_end[s] - 1] = s


@wp.kernel
def narrow_manifold(g: Geometry, bodies: solve.Bodies, statics: solve.Bodies, sc: Scratch):
    e = sc.listed[wp.tid()]
    ig = e // PAIRS
    o = sc.other[e]
    margin = sc.margin[e]
    apos = xyz(bodies.pos[ig])
    arot = bodies.rot[ig]
    ra = bodies.inv[ig][3]
    ainfo = bodies.info[ig]
    bpos = xyz(b_pos(bodies, statics, o))
    brot = b_rot(bodies, statics, o)
    rb = b_radius(bodies, statics, o)
    binfo = b_info(bodies, statics, o)
    merge = merge_of(ra, rb)
    ia = g.info[int(ainfo[0])]
    ib = g.info[int(binfo[0])]
    na = int(ia[2])
    m = Manifold()
    count = int(0)
    nsum = wp.vec3(0.0, 0.0, 0.0)
    first = sc.slot_end[e] - sc.slots[e]
    lo = int(0)
    hi = int(0)
    if sc.slots[e] > 0:
        hi = sc.hit_end[sc.slot_end[e] - 1]
        if first > 0:
            lo = sc.hit_end[first - 1]
    for j in range(lo, hi):
        hs = sc.hit_slot[j]
        k = hs - first
        v = sc.val[hs]
        n = xyz(v)
        d = v[3]
        # A's sample: (w, w - n (d + sw), n, ra = sw); B's: (w - n (d + sw), w, -n, rb = sw). One add for both, so
        # the manifold's code is here once.
        on_a = k < na
        index = int(ib[1]) + k - na
        spos = bpos
        srot = brot
        if on_a:
            index = int(ia[1]) + k
            spos = apos
            srot = arot
        smp = g.samples[index]
        w = to_world(spos, srot, xyz(smp))
        sw = smp[3]
        inner = w - n * (d + sw)
        pa = inner
        pb = w
        nn = -n
        cra = float(0.0)
        crb = sw
        if on_a:
            pa = w
            pb = inner
            nn = n
            cra = sw
            crb = 0.0
        m, count, nsum = add(m, count, nsum, pa, pb, nn, d, cra, crb, merge, margin)
    # Two flat-sided shapes: refined next, from the deepest point found so far (or between the centres).
    ka = int(ia[0])
    kb = int(ib[0])
    flat_a = ka == geo.K_BOX or ka == geo.K_SDF
    flat_b = kb == geo.K_BOX or kb == geo.K_SDF
    st = wp.vec4(0.0)
    if flat_a and flat_b and ((ainfo[1] | binfo[1]) & PIECE) == wp.uint32(0):
        start = (apos + bpos) * 0.5
        if count > 0:
            start = deepest_middle(m, count)
        st = wp.vec4(start[0], start[1], start[2], 1.0)
    sc.start[e] = st
    sc.m[e] = m
    sc.count[e] = count
    sc.nsum[e] = nsum


@wp.kernel
def narrow_refine(g: Geometry, bodies: solve.Bodies, statics: solve.Bodies, sc: Scratch):
    """The deepest point of side X's surface inside Y (side 0: X = A; side 1: X = B), found by stepping down Y's field
    and back onto X's surface: REFINE_STEPS times onto X then deeper into Y, then onto X once more and Y's distance
    there. Written as one loop of half-steps (even: onto X; odd: into Y; the last: Y's distance, and its normal if
    within the margin), each with one distance and one gradient, so the SDF evaluator is in the code twice; the
    operations and their order are the chain's."""
    t = wp.tid()
    side = t % 2
    e = sc.listed[t // 2]
    st = sc.start[e]
    if st[3] == 0.0:
        return
    ig = e // PAIRS
    o = sc.other[e]
    margin = sc.margin[e]
    apos = xyz(bodies.pos[ig])
    arot = bodies.rot[ig]
    ra = bodies.inv[ig][3]
    sa = int(bodies.info[ig][0])
    bpos = xyz(b_pos(bodies, statics, o))
    brot = b_rot(bodies, statics, o)
    rb = b_radius(bodies, statics, o)
    sb = int(b_info(bodies, statics, o)[0])
    xpos = apos
    xrot = arot
    xs = sa
    ypos = bpos
    yrot = brot
    ys = sb
    if side == 1:
        xpos = bpos
        xrot = brot
        xs = sb
        ypos = apos
        yrot = arot
        ys = sa
    p = wp.vec3(st[0], st[1], st[2])
    step_length = float(0.25 * wp.min(ra, rb))
    d = float(0.0)
    gg = wp.vec3(0.0, 0.0, 0.0)
    within = float(0.0)
    last = 2 * REFINE_STEPS + 1
    h = int(0)
    while h <= last:
        on_x = (h % 2) == 0
        cpos = ypos
        crot = yrot
        cs = ys
        if on_x:
            cpos = xpos
            crot = xrot
            cs = xs
        q = to_body(cpos, crot, p)
        dist = float(0.0)
        if on_x or h == last:
            dist = geo.distance(g, cs, q)
        grad = wp.vec3(0.0, 0.0, 0.0)
        if h != last or dist < margin:
            grad = qrot(crot, geo.gradient(g, cs, q))
        if on_x:
            p = p - grad * dist                      # onto X's surface
        elif h < last:
            p = p - grad * step_length               # deeper into Y
            step_length = step_length * 0.6
        else:
            d = dist
            if dist < margin:
                gg = grad
                within = 1.0
        h += 1
    sc.rp[e * 2 + side] = wp.vec4(p[0], p[1], p[2], d)
    sc.rg[e * 2 + side] = wp.vec4(gg[0], gg[1], gg[2], within)


@wp.kernel
def narrow_finish(bodies: solve.Bodies, statics: solve.Bodies, pairs: solve.Pairs, sc: Scratch):
    e = sc.listed[wp.tid()]
    ig = e // PAIRS
    o = sc.other[e]
    margin = sc.margin[e]
    apos = xyz(bodies.pos[ig])
    arot = bodies.rot[ig]
    ra = bodies.inv[ig][3]
    bpos = xyz(b_pos(bodies, statics, o))
    brot = b_rot(bodies, statics, o)
    rb = b_radius(bodies, statics, o)
    merge = merge_of(ra, rb)
    m = Manifold(sc.m[e])
    count = int(sc.count[e])
    nsum = wp.vec3(sc.nsum[e])
    if sc.start[e][3] != 0.0:
        r = sc.rp[e * 2]
        q = sc.rg[e * 2]
        if q[3] != 0.0:
            p = xyz(r)
            gg = xyz(q)
            m, count, nsum = add(m, count, nsum, p, p - gg * r[3], gg, r[3], 0.0, 0.0, merge, margin)
        r = sc.rp[e * 2 + 1]
        q = sc.rg[e * 2 + 1]
        if q[3] != 0.0:
            p = xyz(r)
            gg = xyz(q)
            m, count, nsum = add(m, count, nsum, p - gg * r[3], p, -gg, r[3], 0.0, 0.0, merge, margin)
    m = agree(m, count, nsum)
    pairs.contacts[e] = wp.uint32(count)
    for c in range(4):   # (fixed, so the manifold stays in registers)
        if c < count:
            pa = row3(m, c, 0)
            pb = row3(m, c, 3)
            n = row3(m, c, 6)
            k = e * 4 + c
            pairs.normal[k] = wp.vec4(n[0], n[1], n[2], m[c, 9])
            ba = to_body(apos, arot, pa)
            bb = to_body(bpos, brot, pb)
            pairs.anchor_a[k] = wp.vec4(ba[0], ba[1], ba[2], m[c, 10])
            pairs.anchor_b[k] = wp.vec4(bb[0], bb[1], bb[2], m[c, 11])
            pairs.lam[k] = wp.vec4(0.0, 0.0, 0.0, 0.0)


def _scratch(batch, n: int, slots: int) -> Scratch:
    """The stages' buffers, made once per batch; the slot buffers grow (to a power of two) when a narrow phase needs
    more."""
    sc = getattr(batch, "_narrow_scratch", None)
    dev = batch.device
    if sc is None:
        sc = Scratch()
        sc.slots = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.slot_end = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.active = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.active_end = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.listed = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.totals = wp.zeros(2, dtype=wp.int32, device=dev)
        sc.other = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.margin = wp.zeros(n, dtype=float, device=dev)
        sc.m = wp.zeros(n, dtype=Manifold, device=dev)
        sc.count = wp.zeros(n, dtype=wp.int32, device=dev)
        sc.nsum = wp.zeros(n, dtype=wp.vec3, device=dev)
        sc.start = wp.zeros(n, dtype=wp.vec4, device=dev)
        sc.rp = wp.zeros(2 * n, dtype=wp.vec4, device=dev)
        sc.rg = wp.zeros(2 * n, dtype=wp.vec4, device=dev)
        sc.owner = wp.zeros(1, dtype=wp.int32, device=dev)
        sc.hit = wp.zeros(1, dtype=wp.int32, device=dev)
        sc.val = wp.zeros(1, dtype=wp.vec4, device=dev)
        sc.hit_end = wp.zeros(1, dtype=wp.int32, device=dev)
        sc.hit_slot = wp.zeros(1, dtype=wp.int32, device=dev)
        batch._narrow_scratch = sc
    if slots > sc.hit.shape[0]:
        size = 1 << (slots - 1).bit_length()
        sc.owner = wp.zeros(size, dtype=wp.int32, device=dev)
        sc.hit = wp.zeros(size, dtype=wp.int32, device=dev)
        sc.val = wp.zeros(size, dtype=wp.vec4, device=dev)
        sc.hit_end = wp.zeros(size, dtype=wp.int32, device=dev)
        sc.hit_slot = wp.zeros(size, dtype=wp.int32, device=dev)
    return sc


def narrow_phase(batch, refresh: bool) -> None:
    """Every owned entry's contacts (refresh: again, mid-step, those of coloured or left-over pairs of which a body
    moves), in the stages above. One read-back: the numbers of sample slots and of collided entries."""
    n = batch.counts["entries"]
    if n == 0:
        return
    s = getattr(batch, "_narrow_structs", None)
    if s is None:
        s = batch._narrow_structs = solve.structs(batch)
    bodies, statics, pairs, worlds = s
    dev = batch.device
    g = geo.make(batch)
    sc = _scratch(batch, n, 0)
    wp.launch(narrow_pairs, dim=n, device=dev, inputs=[g, bodies, statics, pairs, worlds, 1 if refresh else 0, sc])
    wp.utils.array_scan(sc.slots, sc.slot_end, inclusive=True)
    wp.utils.array_scan(sc.active, sc.active_end, inclusive=True)
    wp.launch(narrow_totals, dim=1, device=dev, inputs=[sc, n])
    total, listed = (int(x) for x in sc.totals.numpy())
    if listed == 0:
        return
    sc = _scratch(batch, n, total)
    wp.launch(narrow_owners, dim=n, device=dev, inputs=[sc])
    if total:
        wp.launch(narrow_samples, dim=total, device=dev, inputs=[g, bodies, statics, sc])
        wp.utils.array_scan(sc.hit[:total], sc.hit_end[:total], inclusive=True)
        wp.launch(narrow_hits, dim=total, device=dev, inputs=[sc])
    wp.launch(narrow_manifold, dim=listed, device=dev, inputs=[g, bodies, statics, sc])
    wp.launch(narrow_refine, dim=2 * listed, device=dev, inputs=[g, bodies, statics, sc])
    wp.launch(narrow_finish, dim=listed, device=dev, inputs=[bodies, statics, pairs, sc])
