"""The narrow phase in Warp: PhysicsCPU+Narrow.swift's `narrowEntry` and PhysicsShapes.collide / PhysicsManifold
(Sources/Physics/PhysicsCollide.swift), one thread per entry, its samples walked in order, the manifold in a local
4 x 12 matrix (a candidate a row: pointA, pointB, normal, separation, radiusA, radiusB).

Not ported: the weld branch (no pile has welds) and NarrowMemo (it only gives back what `collide` would find again).
"""
import warp as wp

from . import geometry as geo
from . import solve
from .geometry import Geometry, cross3, qconj, qrot
from .wmath import NONE, PAIRS, PIECE, STATIC, moves, xyz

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


@wp.func
def add(m_in: Manifold, count: int, nsum: wp.vec3, pa: wp.vec3, pb: wp.vec3, n: wp.vec3, sep: float, ra: float,
        rb: float, merge: float, margin: float):
    """PhysicsManifold.add: returns (manifold, count, normalSum)."""
    m = Manifold(m_in)
    ns = nsum + n * (margin - sep)
    cm = middle(pa, pb, n, ra, rb)
    for i in range(count):
        d = row_middle(m, i) - cm
        if wp.length_sq(d) < merge * merge:
            if sep < m[i, 9]:
                m = set_row(m, i, pa, pb, n, sep, ra, rb)
            return m, count, ns
    if count < 4:
        m = set_row(m, count, pa, pb, n, sep, ra, rb)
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
    if best >= 0:
        m = set_row(m, best, pa, pb, n, sep, ra, rb)
    return m, count, ns


@wp.func
def deepest_middle(m: Manifold, count: int) -> wp.vec3:
    """The middle of the deepest point (the first of equals); count > 0."""
    d = int(0)
    for i in range(1, count):
        if m[i, 9] < m[d, 9]:
            d = i
    return row_middle(m, d)


@wp.func
def agree(m_in: Manifold, count: int, nsum: wp.vec3) -> Manifold:
    m = Manifold(m_in)
    l = wp.length(nsum)
    if l > 0.0:
        n = nsum / l
        for i in range(count):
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


@wp.func
def collide(g: Geometry, sa: int, sb: int, apos: wp.vec3, arot: wp.vec4, ra: float, ainfo1: wp.uint32,
            bpos: wp.vec3, brot: wp.vec4, rb: float, binfo1: wp.uint32, margin: float):
    """PhysicsShapes.collide: returns (manifold, count) of A (shape sa) against B (shape sb)."""
    rbm = float(ra)
    if rb > 0.0:
        rbm = rb
    merge = 0.05 * wp.min(ra, rbm)
    kb = int(g.info[sb][0])
    plane = kb == geo.K_PLANE or kb == geo.K_HEIGHTFIELD
    m = Manifold()
    count = int(0)
    nsum = wp.vec3(0.0, 0.0, 0.0)

    # A's samples against B's distance.
    ia = g.info[sa]
    for i in range(int(ia[1]), int(ia[1] + ia[2])):
        s = g.samples[i]
        w = to_world(apos, arot, xyz(s))
        sw = s[3]
        if not plane:
            if wp.length_sq(w - bpos) > (rb + sw + margin) * (rb + sw + margin):
                continue
        q = to_body(bpos, brot, w)
        d = geo.distance(g, sb, q) - sw
        if d >= margin:
            continue
        n = qrot(brot, geo.gradient(g, sb, q))
        m, count, nsum = add(m, count, nsum, w, w - n * (d + sw), n, d, sw, 0.0, merge, margin)

    # B's samples against A's distance (a plane has none).
    ib = g.info[sb]
    for i in range(int(ib[1]), int(ib[1] + ib[2])):
        s = g.samples[i]
        w = to_world(bpos, brot, xyz(s))
        sw = s[3]
        if wp.length_sq(w - apos) > (ra + sw + margin) * (ra + sw + margin):
            continue
        q = to_body(apos, arot, w)
        d = geo.distance(g, sa, q) - sw
        if d >= margin:
            continue
        gr = qrot(arot, geo.gradient(g, sa, q))
        m, count, nsum = add(m, count, nsum, w - gr * (d + sw), w, -gr, d, 0.0, sw, merge, margin)

    # Two flat-sided shapes: the deepest point of each one's surface inside the other, found by stepping down the
    # other's field and back onto the surface.
    ka = int(ia[0])
    flat_a = ka == geo.K_BOX or ka == geo.K_SDF
    flat_b = kb == geo.K_BOX or kb == geo.K_SDF
    if flat_a and flat_b and ((ainfo1 | binfo1) & PIECE) == wp.uint32(0):
        start = (apos + bpos) * 0.5
        if count > 0:
            start = deepest_middle(m, count)
        step0 = 0.25 * wp.min(ra, rb)
        for side in range(2):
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
            p = start
            step_length = float(step0)
            for _ in range(REFINE_STEPS):
                qx = to_body(xpos, xrot, p)
                p = p - qrot(xrot, geo.gradient(g, xs, qx)) * geo.distance(g, xs, qx)      # onto X's surface
                qy = to_body(ypos, yrot, p)
                p = p - qrot(yrot, geo.gradient(g, ys, qy)) * step_length                    # deeper into Y
                step_length = step_length * 0.6
            qx = to_body(xpos, xrot, p)
            p = p - qrot(xrot, geo.gradient(g, xs, qx)) * geo.distance(g, xs, qx)
            qy = to_body(ypos, yrot, p)
            d = geo.distance(g, ys, qy)
            if d >= margin:
                continue
            gg = qrot(yrot, geo.gradient(g, ys, qy))
            if side == 0:
                m, count, nsum = add(m, count, nsum, p, p - gg * d, gg, d, 0.0, 0.0, merge, margin)
            else:
                m, count, nsum = add(m, count, nsum, p - gg * d, p, -gg, d, 0.0, 0.0, merge, margin)
    m = agree(m, count, nsum)
    return m, count


# ---------------------------------------------------------------- the kernel


@wp.kernel
def narrow_kernel(g: Geometry, bodies: solve.Bodies, statics: solve.Bodies, pairs: solve.Pairs, worlds: solve.Worlds,
                  refresh: int):
    e = wp.tid()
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
    if is_static:
        j = worlds.static_first[w] + int(code & ~STATIC)

    apos4 = bodies.pos[ig]
    ainfo = bodies.info[ig]
    avel = xyz(bodies.vel[ig])
    aang = xyz(bodies.ang[ig])
    ainv = bodies.inv[ig]
    arot = bodies.rot[ig]
    bpos4 = wp.vec4(0.0)
    binfo = wp.vec4ui(wp.uint32(0))
    bvel = wp.vec3(0.0, 0.0, 0.0)
    bang = wp.vec3(0.0, 0.0, 0.0)
    binv = wp.vec4(0.0)
    brot = wp.vec4(0.0, 0.0, 0.0, 1.0)
    if is_static:
        bpos4 = statics.pos[j]
        binfo = statics.info[j]
        bvel = xyz(statics.vel[j])
        bang = xyz(statics.ang[j])
        binv = statics.inv[j]
        brot = statics.rot[j]
    else:
        bpos4 = bodies.pos[j]
        binfo = bodies.info[j]
        bvel = xyz(bodies.vel[j])
        bang = xyz(bodies.ang[j])
        binv = bodies.inv[j]
        brot = bodies.rot[j]

    # A refresh: the coloured pairs (with contacts at the step's start) of which a body moves.
    if refresh != 0:
        if pairs.pad[e] == NONE:
            return
        if (not moves(apos4, ainfo)) and (not moves(bpos4, binfo)):
            return

    grid = worlds.grid[w]
    closing = (wp.length(avel) + wp.length(bvel) + wp.length(aang) * ainv[3] + wp.length(bang) * binv[3]) * grid[3]
    margin = grid[1] + closing
    apos = xyz(apos4)
    bpos = xyz(bpos4)
    m, count = collide(g, int(ainfo[0]), int(binfo[0]), apos, arot, ainv[3], ainfo[1], bpos, brot, binv[3], binfo[1],
                       margin)
    pairs.contacts[e] = wp.uint32(count)
    for c in range(count):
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


def narrow_phase(batch, refresh: bool) -> None:
    """Every owned entry's contacts (refresh: again, mid-step, those of coloured or left-over pairs of which a body
    moves), one thread per entry."""
    n = batch.counts["entries"]
    if n == 0:
        return
    s = getattr(batch, "_narrow_structs", None)
    if s is None:
        s = batch._narrow_structs = solve.structs(batch)
    bodies, statics, pairs, worlds = s
    wp.launch(narrow_kernel, dim=n, device=batch.device,
              inputs=[geo.make(batch), bodies, statics, pairs, worlds, 1 if refresh else 0])
