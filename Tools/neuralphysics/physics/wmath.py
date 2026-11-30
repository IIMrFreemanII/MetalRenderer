"""Quaternions (x, y, z, w as a vec4) and helpers, written as EngineCore's QuaternionMath / PhysicsMath and
Physics.metal's physConj, physTurn, physInvInertia write them, operation for operation (so a float32 step rounds as
the engine's does, but for the compiler's fused multiply-adds)."""
import warp as wp

# Every kernel module's Warp options (`wp.set_module_options(MODULE_OPTIONS)` after its imports):
#   enable_backward  off: the port is never differentiated, and adjoints add to what NVRTC compiles (24 s -> 9 s for
#                    broad.py on an L4).
#   fuse_fp          off: no multiply-adds the source doesn't write (wmath.fma). Warp writes each operation as a
#                    statement of its own, so clang on the CPU never fuses them, and the engine's release build rounds
#                    them one by one; NVRTC's default (--fmad=true) would fuse across statements.
MODULE_OPTIONS = {"enable_backward": False, "fuse_fp": False}

# Flags (Physics.swift): GPUPhysicsBody.info.y
ASLEEP = wp.constant(wp.uint32(1))
KINEMATIC = wp.constant(wp.uint32(2))
DISABLED = wp.constant(wp.uint32(4))
PIECE = wp.constant(wp.uint32(8))
ANCHORED = wp.constant(wp.uint32(16))
STATIC = wp.constant(wp.uint32(0x80000000))
NONE = wp.constant(wp.uint32(0xFFFFFFFF))
LEFTOVER = wp.constant(wp.uint32(0xFFFFFFFE))
ONE_SIDED = wp.constant(wp.uint32(0xFFFFFFFD))
PAIRS = wp.constant(16)       # PhysicsWorld.maxPairs
CONTACTS = wp.constant(4)     # PhysicsWorld.maxContacts
COLOURS = wp.constant(32)     # PhysicsWorld.maxColours
GYRATION = wp.constant(0.15)  # PHYS_GYRATION
PUSH_SPEED = wp.constant(3.0)   # PhysicsWorld.pushSpeed
HOLD_PULL = wp.constant(0.03)
HOLD_DAMPING = wp.constant(8.0)


@wp.func
def xyz(v: wp.vec4) -> wp.vec3:
    return wp.vec3(v[0], v[1], v[2])


@wp.func_native("return fmaf(a, b, c);")
def fmaf_native(a: float, b: float, c: float) -> float:
    ...


@wp.func
def fma(a: float, b: float, c: float) -> float:
    """a * b + c rounded once, as float32's fma (the engine's simd cross): fmaf, an instruction on both the CPU and
    the GPU (Warp has no fma builtin). Emulated in float64 before, which the L4 runs at 1/64 of float32's rate."""
    return fmaf_native(a, b, c)


@wp.func
def cross3(a: wp.vec3, b: wp.vec3) -> wp.vec3:
    """simd's cross as the engine's release build runs it: each component a fused a*b - (c*d). (Its dot and a vec3's
    length are plain sums, left to right, as Warp's.)"""
    return wp.vec3(fma(a[1], b[2], -(a[2] * b[1])), fma(a[2], b[0], -(a[0] * b[2])), fma(a[0], b[1], -(a[1] * b[0])))


@wp.func
def len4(a: wp.vec4) -> float:
    """simd's length of a SIMD4: (x*x + z*z) + (y*y + w*w)."""
    return wp.sqrt((a[0] * a[0] + a[2] * a[2]) + (a[1] * a[1] + a[3] * a[3]))


@wp.func
def qmul(a: wp.vec4, b: wp.vec4) -> wp.vec4:
    av = xyz(a)
    bv = xyz(b)
    v = a[3] * bv + b[3] * av + cross3(av, bv)
    return wp.vec4(v[0], v[1], v[2], a[3] * b[3] - wp.dot(av, bv))


@wp.func
def qrot(q: wp.vec4, v: wp.vec3) -> wp.vec3:
    u = xyz(q)
    t = 2.0 * cross3(u, v)
    return v + q[3] * t + cross3(u, t)


@wp.func
def qconj(q: wp.vec4) -> wp.vec4:
    return wp.vec4(-q[0], -q[1], -q[2], q[3])


@wp.func
def qnormalize(q: wp.vec4) -> wp.vec4:
    l = len4(q)
    if l > 0.0:
        return q / l
    return wp.vec4(0.0, 0.0, 0.0, 1.0)


@wp.func
def qturn(q: wp.vec4, theta: wp.vec3) -> wp.vec4:
    return qnormalize(q + 0.5 * qmul(wp.vec4(theta[0], theta[1], theta[2], 0.0), q))


@wp.func
def inv_inertia(q: wp.vec4, inv: wp.vec3, v: wp.vec3) -> wp.vec3:
    return qrot(q, wp.cw_mul(inv, qrot(qconj(q), v)))


@wp.func
def with_w(v: wp.vec3, w: float) -> wp.vec4:
    return wp.vec4(v[0], v[1], v[2], w)


@wp.func
def distance2(a: wp.vec3, b: wp.vec3) -> float:
    """PhysicsWorld.distance2 / physDistance2: fma(d.z, d.z, fma(d.y, d.y, d.x * d.x))."""
    d = a - b
    return fma(d[2], d[2], fma(d[1], d[1], d[0] * d[0]))


@wp.func
def moves(pos: wp.vec4, info: wp.vec4ui) -> bool:
    return pos[3] > 0.0 and (info[1] & (ASLEEP | DISABLED)) == wp.uint32(0)


@wp.func
def kinematic(info: wp.vec4ui) -> bool:
    return (info[1] & KINEMATIC) != wp.uint32(0)


@wp.func
def priority(e: wp.uint32) -> wp.uint32:
    """physPairPriority: the hash of a world-local entry."""
    x = e * wp.uint32(0x9E3779B1)
    x = x ^ (x >> wp.uint32(16))
    x = x * wp.uint32(0x85EBCA6B)
    x = x ^ (x >> wp.uint32(13))
    return x


@wp.func
def ctz32(x: wp.uint32) -> wp.uint32:
    """Trailing zero bits (32 for 0)."""
    if x == wp.uint32(0):
        return wp.uint32(32)
    n = wp.uint32(0)
    while (x & wp.uint32(1)) == wp.uint32(0):
        x = x >> wp.uint32(1)
        n += wp.uint32(1)
    return n
