"""The engine's shape distances in Warp: PhysicsShapes.sdf / primitive / heightfield / distance / gradient
(Sources/Physics/PhysicsCollide.swift) and SDFVolume.distance, the float operations in the Swift's order.

`Geometry` is the batch's shape tables as one struct of arrays (`make(batch)`, cached on the batch): shapes (GPUPhysicsShape
split in its four vec4s), samples, the SDF shapes' nodes, planes, baked grids. Every index into them is global (layout.py).
"""
import warp as wp

from .wmath import fma, xyz

# GPUPhysicsShape.info.x
K_SDF = wp.constant(0)
K_SPHERE = wp.constant(1)
K_CAPSULE = wp.constant(2)
K_BOX = wp.constant(3)
K_PLANE = wp.constant(4)
K_HEIGHTFIELD = wp.constant(5)
# PhysicsSDFNode.Kind
N_SPHERE = wp.constant(0)
N_BOX = wp.constant(1)
N_TORUS = wp.constant(2)
N_CAPSULE = wp.constant(3)
N_CYLINDER = wp.constant(4)
N_CONE = wp.constant(5)
N_VOLUME = wp.constant(6)
N_CELL = wp.constant(7)


@wp.struct
class Geometry:
    com_pos: wp.array(dtype=wp.vec4)
    com_rot: wp.array(dtype=wp.vec4)
    params: wp.array(dtype=wp.vec4)
    info: wp.array(dtype=wp.vec4ui)
    samples: wp.array(dtype=wp.vec4)
    sdf_ranges: wp.array(dtype=wp.vec2i)
    node_params: wp.array(dtype=wp.vec4)
    node_position: wp.array(dtype=wp.vec3)
    node_inverse: wp.array(dtype=wp.vec4)
    node_scale_smooth: wp.array(dtype=wp.vec2)
    node_kind_op: wp.array(dtype=wp.vec2i)
    node_first_count: wp.array(dtype=wp.vec2i)
    node_plain: wp.array(dtype=wp.int32)
    planes: wp.array(dtype=wp.vec4)
    volume_lo: wp.array(dtype=wp.vec4)
    volume_dims: wp.array(dtype=wp.vec4i)
    volume_border: wp.array(dtype=float)
    volume_cells: wp.array(dtype=float)


def make(batch) -> Geometry:
    """The batch's shape tables as a Geometry (made once, cached as `batch._geometry`)."""
    g = getattr(batch, "_geometry", None)
    if g is None:
        g = Geometry()
        g.com_pos, g.com_rot, g.params, g.info = (batch.shape_com_pos, batch.shape_com_rot, batch.shape_params,
                                                  batch.shape_info)
        g.samples, g.sdf_ranges = batch.samples, batch.sdf_ranges
        g.node_params, g.node_position, g.node_inverse = batch.node_params, batch.node_position, batch.node_inverse
        g.node_scale_smooth, g.node_kind_op, g.node_first_count = (batch.node_scale_smooth, batch.node_kind_op,
                                                                  batch.node_first_count)
        g.node_plain, g.planes = batch.node_plain, batch.planes
        g.volume_lo, g.volume_dims, g.volume_border, g.volume_cells = (batch.volume_lo, batch.volume_dims,
                                                                      batch.volume_border, batch.volume_cells)
        batch._geometry = g
    return g


@wp.func
def cross3(a: wp.vec3, b: wp.vec3) -> wp.vec3:
    """simd's cross as the engine's release build runs it: each component a fused a*b - (c*d)."""
    return wp.vec3(fma(a[1], b[2], -(a[2] * b[1])), fma(a[2], b[0], -(a[0] * b[2])), fma(a[0], b[1], -(a[1] * b[0])))


@wp.func
def qrot(q: wp.vec4, v: wp.vec3) -> wp.vec3:
    """EngineCore's quatRotate (wmath.qrot, with the fused cross)."""
    u = xyz(q)
    t = 2.0 * cross3(u, v)
    return v + q[3] * t + cross3(u, t)


@wp.func
def qconj(q: wp.vec4) -> wp.vec4:
    return wp.vec4(-q[0], -q[1], -q[2], q[3])


@wp.func
def len4(a: wp.vec4) -> float:
    """simd's length of a SIMD4: (x*x + z*z) + (y*y + w*w)."""
    return wp.sqrt((a[0] * a[0] + a[2] * a[2]) + (a[1] * a[1] + a[3] * a[3]))


@wp.func
def max0(e: wp.vec3) -> wp.vec3:
    return wp.vec3(wp.max(e[0], 0.0), wp.max(e[1], 0.0), wp.max(e[2], 0.0))


@wp.func
def direction(v: wp.vec3) -> wp.vec3:
    """PhysicsMath.direction: `v` made unit length (up, if it has none)."""
    l = wp.length(v)
    if l > 1e-12:
        return v / l
    return wp.vec3(0.0, 1.0, 0.0)


@wp.func
def box_distance(q: wp.vec3, b: wp.vec3, r: float) -> float:
    e = wp.vec3(wp.abs(q[0]), wp.abs(q[1]), wp.abs(q[2])) - (b - wp.vec3(r, r, r))
    return wp.length(max0(e)) + wp.min(wp.max(e[0], wp.max(e[1], e[2])), 0.0) - r


@wp.func
def capsule_distance(q: wp.vec3, h: float, r: float) -> float:
    return wp.length(wp.vec3(q[0], q[1] - wp.min(wp.max(q[1], -h), h), q[2])) - r


@wp.func
def box_gradient(q: wp.vec3, b: wp.vec3, r: float) -> wp.vec3:
    e = wp.vec3(wp.abs(q[0]), wp.abs(q[1]), wp.abs(q[2])) - (b - wp.vec3(r, r, r))
    s = wp.vec3(1.0, 1.0, 1.0)
    if q[0] < 0.0:
        s[0] = -1.0
    if q[1] < 0.0:
        s[1] = -1.0
    if q[2] < 0.0:
        s[2] = -1.0
    if e[0] > 0.0 or e[1] > 0.0 or e[2] > 0.0:
        return direction(wp.cw_mul(max0(e), s))
    if e[0] >= e[1] and e[0] >= e[2]:
        return wp.vec3(s[0], 0.0, 0.0)
    if e[1] >= e[2]:
        return wp.vec3(0.0, s[1], 0.0)
    return wp.vec3(0.0, 0.0, s[2])


@wp.func
def volume_sample(g: Geometry, first: int, dx: int, dy: int, x: int, y: int, z: int) -> float:
    return g.volume_cells[first + (z * dy + y) * dx + x]


@wp.func
def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


@wp.func
def volume_distance(g: Geometry, v: int, p: wp.vec3) -> float:
    """SDFVolume.distance: trilinear; outside the grid its distance plus the least sample of its faces."""
    lo4 = g.volume_lo[v]
    dm = g.volume_dims[v]
    lo = xyz(lo4)
    cell = lo4[3]
    hi = lo + wp.vec3(float(dm[0] - 1), float(dm[1] - 1), float(dm[2] - 1)) * cell
    q = wp.vec3(wp.min(wp.max(p[0], lo[0]), hi[0]), wp.min(wp.max(p[1], lo[1]), hi[1]),
                wp.min(wp.max(p[2], lo[2]), hi[2]))
    outside = wp.length(p - q)
    gp = (q - lo) / cell
    ix = wp.min(int(wp.floor(gp[0])), dm[0] - 2)
    iy = wp.min(int(wp.floor(gp[1])), dm[1] - 2)
    iz = wp.min(int(wp.floor(gp[2])), dm[2] - 2)
    fx = gp[0] - float(ix)
    fy = gp[1] - float(iy)
    fz = gp[2] - float(iz)
    f = dm[3]
    c00 = lerp(volume_sample(g, f, dm[0], dm[1], ix, iy, iz), volume_sample(g, f, dm[0], dm[1], ix + 1, iy, iz), fx)
    c10 = lerp(volume_sample(g, f, dm[0], dm[1], ix, iy + 1, iz), volume_sample(g, f, dm[0], dm[1], ix + 1, iy + 1, iz), fx)
    c01 = lerp(volume_sample(g, f, dm[0], dm[1], ix, iy, iz + 1), volume_sample(g, f, dm[0], dm[1], ix + 1, iy, iz + 1), fx)
    c11 = lerp(volume_sample(g, f, dm[0], dm[1], ix, iy + 1, iz + 1),
               volume_sample(g, f, dm[0], dm[1], ix + 1, iy + 1, iz + 1), fx)
    inside = lerp(lerp(c00, c10, fy), lerp(c01, c11, fy), fz)
    if outside > 0.0:
        return outside + wp.min(g.volume_border[v], inside)
    return inside


@wp.func
def primitive(g: Geometry, n: int, q: wp.vec3) -> float:
    """A node's primitive's distance at `q` (its own space)."""
    k = g.node_params[n]
    kind = g.node_kind_op[n][0]
    d = float(0.0)
    if kind == N_SPHERE:
        d = wp.length(q) - k[0]
    elif kind == N_BOX:
        d = box_distance(q, xyz(k), k[3])
    elif kind == N_TORUS:
        t = wp.vec2(wp.length(wp.vec2(q[0], q[2])) - k[0], q[1])
        d = wp.length(t) - k[1]
    elif kind == N_CAPSULE:
        d = capsule_distance(q, k[0], k[1])
    elif kind == N_CYLINDER:
        h = k[0]
        r = k[1]
        rr = k[2]
        e = wp.vec2(wp.length(wp.vec2(q[0], q[2])) - (r - rr), wp.abs(q[1]) - (h - rr))
        d = wp.min(wp.max(e[0], e[1]), 0.0) + wp.length(wp.vec2(wp.max(e[0], 0.0), wp.max(e[1], 0.0))) - rr
    elif kind == N_CONE:
        h = k[0]
        r1 = k[1]
        r2 = k[2]
        p = wp.vec2(wp.length(wp.vec2(q[0], q[2])), q[1])
        k1 = wp.vec2(r2, h)
        k2 = wp.vec2(r2 - r1, 2.0 * h)
        rim = r2
        if p[1] < 0.0:
            rim = r1
        ca = wp.vec2(p[0] - wp.min(p[0], rim), wp.abs(p[1]) - h)
        cb = p - k1 + k2 * wp.min(wp.max(wp.dot(k1 - p, k2) / wp.dot(k2, k2), 0.0), 1.0)
        s = float(1.0)
        if cb[0] < 0.0 and ca[1] < 0.0:
            s = -1.0
        d = s * wp.sqrt(wp.min(wp.dot(ca, ca), wp.dot(cb, cb)))
    elif kind == N_VOLUME:
        d = volume_distance(g, g.node_first_count[n][0], q)
    else:
        first = g.node_first_count[n][0]
        count = g.node_first_count[n][1]
        acc = float(-1.0e38)
        for j in range(count):
            plane = g.planes[first + j]
            acc = wp.max(acc, wp.dot(xyz(plane), q) - plane[3])
        d = acc
    return d


@wp.func
def smooth_min(a: float, b: float, k: float) -> float:
    if k > 0.0:
        h = wp.max(k - wp.abs(a - b), 0.0) / k
        return wp.min(a, b) - h * h * k * 0.25
    return wp.min(a, b)


@wp.func
def join(a: float, b: float, op: int, k: float) -> float:
    """sdfJoin's distance: union, subtract, intersect."""
    if op == 0:
        return smooth_min(a, b, k)
    if op == 1:
        return -smooth_min(-a, b, k)
    return -smooth_min(-a, -b, k)


# Inline, like everything: a call out of line copied the Geometry struct (its 18 array handles, 1.3 KB) through local
# memory at every distance, which made the narrow phase memory-bound. Keep the call sites few instead: each of the
# narrow phase's kernels has one distance and one gradient (whose four taps are one `while` loop), so the evaluator is
# in its code twice. With it inlined at every call (about 140), NVRTC took over 10 minutes.
@wp.func
def sdf_distance(g: Geometry, index: int, p: wp.vec3) -> float:
    """SDF shape `index`'s distance at `p` (its row of sdf_ranges)."""
    rng = g.sdf_ranges[index]
    d = float(0.0)
    for i in range(rng[1]):
        n = rng[0] + i
        q = p
        scale_smooth = g.node_scale_smooth[n]
        if g.node_plain[n] == 0:
            q = qrot(g.node_inverse[n], p - g.node_position[n]) / scale_smooth[0]
        b = scale_smooth[0] * primitive(g, n, q)
        if i == 0:
            d = b
        else:
            d = join(d, b, g.node_kind_op[n][1], scale_smooth[1])
    return d


@wp.func
def height_at(g: Geometry, first: int, nx: int, nz: int, i: int, j: int) -> float:
    n = wp.min(wp.max(j, 0), nz - 1) * nx + wp.min(wp.max(i, 0), nx - 1)
    return g.samples[first + n // 4][n % 4]


@wp.func
def heightfield_height(g: Geometry, s: int, x: float, z: float) -> float:
    """A heightfield's height under (x, z): bilinear between its samples, held at its edges."""
    k = g.params[s]
    nx = int(k[3])
    nz = int(g.com_pos[s][0])
    first = int(g.info[s][3])
    gx = (x - k[0]) / k[2]
    gz = (z - k[1]) / k[2]
    fx = wp.min(wp.max(gx, 0.0), float(nx - 1))
    fz = wp.min(wp.max(gz, 0.0), float(nz - 1))
    i = wp.min(int(fx), nx - 2)
    j = wp.min(int(fz), nz - 2)
    u = fx - float(i)
    v = fz - float(j)
    h00 = height_at(g, first, nx, nz, i, j)
    h10 = height_at(g, first, nx, nz, i + 1, j)
    h01 = height_at(g, first, nx, nz, i, j + 1)
    h11 = height_at(g, first, nx, nz, i + 1, j + 1)
    a = h00 + (h10 - h00) * u
    b = h01 + (h11 - h01) * u
    return a + (b - a) * v


@wp.func
def heightfield_gradient(g: Geometry, s: int, p: wp.vec3) -> wp.vec3:
    e = g.params[s][2] * 0.5
    dx = heightfield_height(g, s, p[0] + e, p[2]) - heightfield_height(g, s, p[0] - e, p[2])
    dz = heightfield_height(g, s, p[0], p[2] + e) - heightfield_height(g, s, p[0], p[2] - e)
    v = wp.vec3(-dx, 2.0 * e, -dz)
    return v / wp.length(v)


@wp.func
def distance(g: Geometry, s: int, p: wp.vec3) -> float:
    """Shape `s`'s distance at `p` (its body's space)."""
    k = g.params[s]
    kind = int(g.info[s][0])
    if kind == K_SPHERE:
        return wp.length(p) - k[0]
    if kind == K_CAPSULE:
        return capsule_distance(p, k[0], k[1])
    if kind == K_BOX:
        return box_distance(p, xyz(k), k[3])
    if kind == K_PLANE:
        return p[1]
    if kind == K_HEIGHTFIELD:
        return (p[1] - heightfield_height(g, s, p[0], p[2])) * g.com_pos[s][1]
    q = qrot(g.com_rot[s], p) + xyz(g.com_pos[s])
    return sdf_distance(g, int(g.info[s][3]), q)


@wp.func
def gradient(g: Geometry, s: int, p: wp.vec3) -> wp.vec3:
    """The distance's direction of increase at `p`, unit length: exact for the simple primitives, otherwise the
    tetrahedral gradient (four taps, step 1e-3)."""
    k = g.params[s]
    kind = int(g.info[s][0])
    if kind == K_PLANE:
        return wp.vec3(0.0, 1.0, 0.0)
    if kind == K_HEIGHTFIELD:
        return heightfield_gradient(g, s, p)
    if kind == K_SPHERE:
        return direction(p)
    if kind == K_CAPSULE:
        return direction(wp.vec3(p[0], p[1] - wp.min(wp.max(p[1], -k[0]), k[0]), p[2]))
    if kind == K_BOX:
        return box_gradient(p, xyz(k), k[3])
    h = 1.0e-3
    gr = wp.vec3(0.0, 0.0, 0.0)
    tap = int(0)
    while tap < 4:   # the taps (1,-1,-1), (-1,-1,1), (-1,1,-1), (1,1,1) in order; a while loop, so one distance in the code
        tx = float(1.0)
        ty = float(1.0)
        tz = float(1.0)
        if tap == 1 or tap == 2:
            tx = -1.0
        if tap < 2:
            ty = -1.0
        if tap == 0 or tap == 2:
            tz = -1.0
        t = wp.vec3(tx, ty, tz)
        gr += t * distance(g, s, p + t * h)
        tap += 1
    l = wp.length(gr)
    if l > 0.0:
        return gr / l
    return wp.vec3(0.0, 1.0, 0.0)
