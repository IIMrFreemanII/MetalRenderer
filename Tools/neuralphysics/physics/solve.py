"""The substeps and the settle (PhysicsCPU+Substeps.swift, PhysicsCPU+Joints.swift settle; Physics.metal
physIntegrate, physHold, physPushPair, physTakeVelocities, physKickPair and physicsSubstepsKernel's settle).

A colour's pairs are one launch over every world's; the leftovers one thread per world, in entry order. A pair's
contacts are solved one after the other, each on both bodies at once, from the bodies as the pair read them.
"""
import warp as wp

from .wmath import (ASLEEP, CONTACTS, cross3, GYRATION, HOLD_DAMPING, HOLD_PULL, LEFTOVER, MODULE_OPTIONS, NONE, PAIRS,
                    PUSH_SPEED, STATIC, inv_inertia, kinematic, moves, qconj, qmul, qrot, qturn, with_w, xyz)

wp.set_module_options(MODULE_OPTIONS)


@wp.struct
class Bodies:
    pos: wp.array(dtype=wp.vec4)
    rot: wp.array(dtype=wp.vec4)
    vel: wp.array(dtype=wp.vec4)
    ang: wp.array(dtype=wp.vec4)
    ppos: wp.array(dtype=wp.vec4)
    prot: wp.array(dtype=wp.vec4)
    inv: wp.array(dtype=wp.vec4)
    info: wp.array(dtype=wp.vec4ui)


@wp.struct
class Body:
    pos: wp.vec4
    rot: wp.vec4
    vel: wp.vec4
    ang: wp.vec4
    ppos: wp.vec4
    prot: wp.vec4
    inv: wp.vec4
    info: wp.vec4ui


@wp.struct
class Pairs:
    count: wp.array(dtype=wp.uint32)
    partner: wp.array(dtype=wp.uint32)
    contacts: wp.array(dtype=wp.uint32)
    link: wp.array(dtype=wp.uint32)
    pad: wp.array(dtype=wp.uint32)
    normal: wp.array(dtype=wp.vec4)
    anchor_a: wp.array(dtype=wp.vec4)
    anchor_b: wp.array(dtype=wp.vec4)
    lam: wp.array(dtype=wp.vec4)


@wp.struct
class Worlds:
    world_of: wp.array(dtype=wp.int32)
    body_first: wp.array(dtype=wp.int32)
    body_count: wp.array(dtype=wp.int32)
    static_first: wp.array(dtype=wp.int32)
    gravity: wp.array(dtype=wp.vec4)
    grid: wp.array(dtype=wp.vec4)
    sleep: wp.array(dtype=wp.vec4)
    rolling: wp.array(dtype=wp.vec4)
    grab_target: wp.array(dtype=wp.vec4)
    grab_anchor: wp.array(dtype=wp.vec4)
    grab_body: wp.array(dtype=wp.uint32)


def structs(batch):
    """The batch's arrays as the kernels' structs (made once; they hold references, not copies)."""
    def bodies(d):
        s = Bodies()
        for k in ["pos", "rot", "vel", "ang", "ppos", "prot", "inv", "info"]:
            setattr(s, k, d[k])
        return s
    p = Pairs()
    p.count, p.partner, p.contacts, p.link, p.pad = (batch.pair_count, batch.pair_partner, batch.pair_contacts,
                                                     batch.pair_link, batch.pair_pad)
    p.normal, p.anchor_a, p.anchor_b, p.lam = batch.c_normal, batch.c_anchor_a, batch.c_anchor_b, batch.c_lambda
    w = Worlds()
    w.world_of, w.body_first, w.body_count, w.static_first = (batch.world_of_body, batch.body_first,
                                                              batch.body_count, batch.static_first)
    w.gravity, w.grid, w.sleep, w.rolling = batch.gravity, batch.grid, batch.sleep, batch.rolling
    w.grab_target, w.grab_anchor, w.grab_body = batch.grab_target, batch.grab_anchor, batch.grab_body
    return bodies(batch.b), bodies(batch.s), p, w


@wp.func
def load(a: Bodies, i: int) -> Body:
    b = Body()
    b.pos = a.pos[i]
    b.rot = a.rot[i]
    b.vel = a.vel[i]
    b.ang = a.ang[i]
    b.ppos = a.ppos[i]
    b.prot = a.prot[i]
    b.inv = a.inv[i]
    b.info = a.info[i]
    return b


@wp.func
def partner_of(code: wp.uint32, w: int, bodies: Bodies, statics: Bodies, worlds: Worlds) -> Body:
    if (code & STATIC) != wp.uint32(0):
        return load(statics, worlds.static_first[w] + int(code & ~STATIC))
    return load(bodies, worlds.body_first[w] + int(code))


@wp.func
def weight(b: Body, r: wp.vec3, n: wp.vec3) -> float:
    """The generalised inverse mass at lever arm r along n (0 for one that doesn't move)."""
    if not moves(b.pos, b.info):
        return 0.0
    rn = cross3(r, n)
    return b.pos[3] + wp.dot(rn, inv_inertia(b.rot, xyz(b.inv), rn))


@wp.func
def turn_weight(b: Body, k: wp.vec3) -> float:
    if not moves(b.pos, b.info):
        return 0.0
    return wp.dot(k, inv_inertia(b.rot, xyz(b.inv), k))


@wp.func
def lever(b: Body, anchor: wp.vec4, n: wp.vec3, sign: float, previous: bool) -> wp.vec3:
    """A contact's lever arm from the body's centre: its anchor turned, then along the normal by its radius
    (A: -n r, B: +n r), at the substep's start pose when `previous` and the body moves (or is kinematic)."""
    m = previous and (moves(b.pos, b.info) or kinematic(b.info))
    q = b.rot
    if m:
        q = b.prot
    return qrot(q, xyz(anchor)) + n * (sign * anchor[3])


@wp.func
def centre(b: Body, previous: bool) -> wp.vec3:
    if previous and (moves(b.pos, b.info) or kinematic(b.info)):
        return xyz(b.ppos)
    return xyz(b.pos)


@wp.func
def shove(b: Body, impulse: wp.vec3, r: wp.vec3) -> Body:
    o = b
    if moves(b.pos, b.info):
        o.pos = with_w(xyz(b.pos) + impulse * b.pos[3], b.pos[3])
        o.rot = qturn(b.rot, inv_inertia(b.rot, xyz(b.inv), cross3(r, impulse)))
    return o


@wp.func
def kick(b: Body, impulse: wp.vec3, r: wp.vec3, twist: wp.vec3) -> Body:
    o = b
    if moves(b.pos, b.info):
        o.vel = with_w(xyz(b.vel) + impulse * b.pos[3], b.vel[3])
        o.ang = with_w(xyz(b.ang) + inv_inertia(b.rot, xyz(b.inv), cross3(r, impulse) + twist), b.ang[3])
    return o


@wp.func
def still_pair(a: Body, b: Body) -> bool:
    return not moves(a.pos, a.info) and not moves(b.pos, b.info)


@wp.kernel
def push_pairs(order: wp.array(dtype=wp.int32), first: int, bodies: Bodies, statics: Bodies, pairs: Pairs,
               worlds: Worlds):
    """PhysicsWorld.pushPair over a run of `order` (a colour's pairs)."""
    t = wp.tid()
    push_pair(order[first + t], bodies, statics, pairs, worlds)


@wp.func
def push_pair(e: int, bodies: Bodies, statics: Bodies, pairs: Pairs, worlds: Worlds):
    i = e // PAIRS
    w = worlds.world_of[i]
    code = pairs.partner[e]
    dynamic = (code & STATIC) == wp.uint32(0)
    a = load(bodies, i)
    b = partner_of(code, w, bodies, statics, worlds)
    if still_pair(a, b):
        return
    h = worlds.gravity[w][3]
    for c in range(int(pairs.contacts[e])):
        ci = e * CONTACTS + c
        nrm = pairs.normal[ci]
        n = xyz(nrm)
        aa = pairs.anchor_a[ci]
        ab = pairs.anchor_b[ci]
        ra = lever(a, aa, n, -1.0, False)
        rb = lever(b, ab, n, 1.0, False)
        pa = centre(a, False) + ra
        pb = centre(b, False) + rb
        va = xyz(a.vel) + cross3(xyz(a.ang), ra)
        vb = xyz(b.vel) + cross3(xyz(b.ang), rb)
        speed = wp.dot(va - vb, n)
        depth = wp.max(wp.dot(pa - pb, n), -PUSH_SPEED * h)
        lam = float(0.0)
        impulse = wp.vec3(0.0)
        if depth < 0.0:
            wsum = weight(a, ra, n) + weight(b, rb, n)
            if wsum > 0.0:
                lam = -depth / wsum
                impulse = n * lam
                # Static friction: undo how far the two points slid past each other this substep, if it takes no
                # more than friction x the normal push.
                qa = centre(a, True) + lever(a, aa, n, -1.0, True)
                qb = centre(b, True) + lever(b, ab, n, 1.0, True)
                slide = (pa - qa) - (pb - qb)
                tangent = slide - n * wp.dot(slide, n)
                l = wp.length(tangent)
                if l > 1e-7:
                    tt = tangent / l
                    wt = weight(a, ra, tt) + weight(b, rb, tt)
                    friction = wp.sqrt(a.vel[3] * b.vel[3])
                    if wt > 0.0 and l / wt < friction * lam:
                        impulse = impulse - tt * (l / wt)
        pairs.lam[ci] = wp.vec4(lam, speed, 0.0, 0.0)
        if lam > 0.0:
            a = shove(a, impulse, ra)
            b = shove(b, -impulse, rb)
    bodies.pos[i] = a.pos
    bodies.rot[i] = a.rot
    if dynamic:
        j = worlds.body_first[w] + int(code)
        bodies.pos[j] = b.pos
        bodies.rot[j] = b.rot


@wp.func
def contact_kick(ci: int, a: Body, b: Body, pairs: Pairs, gravity: wp.vec4, rolling: wp.vec4):
    """PhysicsWorld.contactKick: (impulse on A, twist on A, ra, rb, any)."""
    lam = pairs.lam[ci][0]
    if not (lam > 0.0):
        return wp.vec3(0.0), wp.vec3(0.0), wp.vec3(0.0), wp.vec3(0.0), False
    nrm = pairs.normal[ci]
    n = xyz(nrm)
    h = gravity[3]
    ra = lever(a, pairs.anchor_a[ci], n, -1.0, False)
    rb = lever(b, pairs.anchor_b[ci], n, 1.0, False)
    va = xyz(a.vel) + cross3(xyz(a.ang), ra)
    vb = xyz(b.vel) + cross3(xyz(b.ang), rb)
    v = va - vb
    vn = wp.dot(v, n)
    vt = v - n * vn
    dv = wp.vec3(0.0)
    slide = wp.length(vt)
    if slide > 1e-6:
        friction = wp.sqrt(a.vel[3] * b.vel[3])
        pushed = lam * (weight(a, ra, n) + weight(b, rb, n)) / h
        dv = dv - vt / slide * wp.min(friction * pushed, slide)
    before = pairs.lam[ci][1]
    e = wp.max(a.ang[3], b.ang[3])
    if wp.abs(before) <= 2.0 * wp.length(xyz(gravity)) * h:
        e = 0.0
    dv = dv + n * (-vn + wp.max(-e * before, 0.0))
    impulse = wp.vec3(0.0)
    l = wp.length(dv)
    if l > 1e-7:
        wsum = weight(a, ra, dv / l) + weight(b, rb, dv / l)
        if wsum > 0.0:
            impulse = dv / wsum
    twist = wp.vec3(0.0)
    spin = xyz(a.ang) - xyz(b.ang)
    about = n * wp.dot(spin, n)
    for k in range(2):
        part = about
        resistance = rolling[1]
        if k == 0:
            part = spin - about
            resistance = rolling[0]
        sp = wp.length(part)
        if not (sp > 1e-6):
            continue
        axis = part / sp
        wsum = turn_weight(a, axis) + turn_weight(b, axis)
        if not (wsum > 0.0):
            continue
        twist = twist - axis * wp.min(sp / wsum, resistance * lam / h)
    any_ = not (impulse[0] == 0.0 and impulse[1] == 0.0 and impulse[2] == 0.0
                and twist[0] == 0.0 and twist[1] == 0.0 and twist[2] == 0.0)
    return impulse, twist, ra, rb, any_


@wp.func
def kick_pair(e: int, bodies: Bodies, statics: Bodies, pairs: Pairs, worlds: Worlds):
    i = e // PAIRS
    w = worlds.world_of[i]
    code = pairs.partner[e]
    dynamic = (code & STATIC) == wp.uint32(0)
    a = load(bodies, i)
    b = partner_of(code, w, bodies, statics, worlds)
    if still_pair(a, b):
        return
    g = worlds.gravity[w]
    rl = worlds.rolling[w]
    for c in range(int(pairs.contacts[e])):
        impulse, twist, ra, rb, any_ = contact_kick(e * CONTACTS + c, a, b, pairs, g, rl)
        if not any_:
            continue
        a = kick(a, impulse, ra, twist)
        b = kick(b, -impulse, rb, -twist)
    bodies.vel[i] = a.vel
    bodies.ang[i] = a.ang
    if dynamic:
        j = worlds.body_first[w] + int(code)
        bodies.vel[j] = b.vel
        bodies.ang[j] = b.ang


@wp.kernel
def kick_pairs(order: wp.array(dtype=wp.int32), first: int, bodies: Bodies, statics: Bodies, pairs: Pairs,
               worlds: Worlds):
    t = wp.tid()
    kick_pair(order[first + t], bodies, statics, pairs, worlds)


@wp.kernel
def leftovers(kick_them: int, bodies: Bodies, statics: Bodies, pairs: Pairs, worlds: Worlds):
    """A world's left-over pairs, one after another in entry order (by one thread: the GPU's thread 0)."""
    w = wp.tid()
    lo = worlds.body_first[w] * PAIRS
    hi = lo + worlds.body_count[w] * PAIRS
    for e in range(lo, hi):
        if pairs.pad[e] != LEFTOVER:
            continue
        if kick_them != 0:
            kick_pair(e, bodies, statics, pairs, worlds)
        else:
            push_pair(e, bodies, statics, pairs, worlds)


@wp.func
def hold_once(b_in: Body, target: wp.vec4, anchor: wp.vec4) -> Body:
    """physHold (PhysicsWorld.hold): the held anchor a fraction (HOLD_PULL) of the way to the target, shared between
    moving and turning the body. The solver runs it once a substep; a network's step 16 times after its move."""
    b = b_in
    r = qrot(b.rot, xyz(anchor))
    gap = xyz(target) - (xyz(b.pos) + r)
    l = wp.length(gap)
    if l > 1e-7:
        n = gap / l
        wt = weight(b, r, n)
        if wt > 0.0:
            b = shove(b, n * (l * HOLD_PULL / wt), r)
    return b


@wp.kernel
def apply_wake(bodies: Bodies, wake: wp.array(dtype=wp.uint32)):
    """The step's waking (the CPU's `wake`, in beginStep): who the broad phase woke is awake, its sleep timer 0."""
    i = wp.tid()
    if wake[i] != wp.uint32(0):
        f = bodies.info[i]
        bodies.info[i] = wp.vec4ui(f[0], f[1] & ~ASLEEP, f[2], f[3])
        bodies.ppos[i] = with_w(xyz(bodies.ppos[i]), 0.0)
        wake[i] = wp.uint32(0)


@wp.kernel
def integrate(bodies: Bodies, worlds: Worlds, wake: wp.array(dtype=wp.uint32)):
    """physIntegrate (not kinematic: piles have none), then physHold for the held body."""
    i = wp.tid()
    w = worlds.world_of[i]
    b = load(bodies, i)
    if kinematic(b.info):
        return
    il = wp.uint32(i - worlds.body_first[w])
    tg = worlds.grab_target[w]
    held = tg[3] > 0.0 and worlds.grab_body[w] == il
    if wake[i] != wp.uint32(0) or held:
        b.info = wp.vec4ui(b.info[0], b.info[1] & ~ASLEEP, b.info[2], b.info[3])
        b.ppos = with_w(xyz(b.ppos), 0.0)
        wake[i] = wp.uint32(0)
    g = worlds.gravity[w]
    if moves(b.pos, b.info):
        h = g[3]
        top = worlds.grid[w][2]
        b.ppos = with_w(xyz(b.pos), b.ppos[3])
        b.prot = b.rot
        decay = float(1.0)
        if held:
            decay = wp.max(1.0 - HOLD_DAMPING * h, 0.0)
        b.ang = with_w(xyz(b.ang) * decay, b.ang[3])
        v = xyz(b.vel) * decay + xyz(g) * h
        speed = wp.length(v)
        if speed > top:
            v = v * (top / speed)
        b.vel = with_w(v, b.vel[3])
        b.pos = with_w(xyz(b.pos) + v * h, b.pos[3])
        b.rot = qturn(b.rot, xyz(b.ang) * h)
        if held:
            b = hold_once(b, tg, worlds.grab_anchor[w])
    bodies.pos[i] = b.pos
    bodies.rot[i] = b.rot
    bodies.vel[i] = b.vel
    bodies.ang[i] = b.ang
    bodies.ppos[i] = b.ppos
    bodies.prot[i] = b.prot
    bodies.info[i] = b.info


@wp.kernel
def velocities(bodies: Bodies, worlds: Worlds):
    """physTakeVelocities: each moving body's velocities from how far the substep took it."""
    i = wp.tid()
    b = load(bodies, i)
    if not moves(b.pos, b.info):
        return
    h = worlds.gravity[worlds.world_of[i]][3]
    bodies.vel[i] = with_w((xyz(b.pos) - xyz(b.ppos)) / h, b.vel[3])
    dq = qmul(b.rot, qconj(b.prot))
    if dq[3] < 0.0:
        dq = -dq
    bodies.ang[i] = with_w(2.0 * xyz(dq) / h, b.ang[3])


@wp.kernel
def save_start(bodies: Bodies, start_pos: wp.array(dtype=wp.vec4), start_rot: wp.array(dtype=wp.vec4)):
    i = wp.tid()
    start_pos[i] = bodies.pos[i]
    start_rot[i] = bodies.rot[i]


@wp.func
def still(b: Body, p0: wp.vec4, q0: wp.vec4, sleep: wp.vec4, grid: wp.vec4) -> bool:
    """physStill: the body moved and turned less than a resting one would over the step."""
    moved = wp.length(xyz(b.pos) - xyz(p0))
    turn = xyz(qmul(b.rot, qconj(q0)))
    sine = wp.length(turn)
    if not (moved < sleep[0] * grid[3]):
        return False
    if not (sine > 1e-9):
        return True
    tw = turn_weight(b, turn / sine)
    return not (tw > 0.0) or 2.0 * sine * wp.min(wp.sqrt(b.pos[3] / tw), GYRATION) < sleep[1] * grid[3]


@wp.kernel
def settle_timers(bodies: Bodies, worlds: Worlds, start_pos: wp.array(dtype=wp.vec4),
                  start_rot: wp.array(dtype=wp.vec4)):
    i = wp.tid()
    b = load(bodies, i)
    if not moves(b.pos, b.info):
        return
    w = worlds.world_of[i]
    t = float(0.0)
    if still(b, start_pos[i], start_rot[i], worlds.sleep[w], worlds.grid[w]):
        t = b.ppos[3] + worlds.grid[w][3]
    bodies.ppos[i] = with_w(xyz(b.ppos), t)


@wp.kernel
def settle_who(bodies: Bodies, pairs: Pairs, worlds: Worlds, wake: wp.array(dtype=wp.uint32)):
    """Who may sleep (into `wake`): still long enough, and no touching body that moves has been still for less than
    half of that."""
    i = wp.tid()
    w = worlds.world_of[i]
    first = worlds.body_first[w]
    sl = worlds.sleep[w]
    settled = moves(bodies.pos[i], bodies.info[i]) and bodies.ppos[i][3] > sl[2]
    for k in range(int(pairs.count[i])):
        if not settled:
            break
        e = i * PAIRS + k
        partner = pairs.partner[e]
        lk = pairs.link[e]
        if (partner & STATIC) != wp.uint32(0) or lk == NONE:
            continue
        if pairs.contacts[first * PAIRS + int(lk)] == wp.uint32(0):
            continue
        o = first + int(partner)
        mass = bodies.pos[o][3]
        settled = not (mass > 0.0 and bodies.ppos[o][3] <= sl[2] * 0.5)
    if settled:
        wake[i] = wp.uint32(1)
    else:
        wake[i] = wp.uint32(0)


@wp.kernel
def settle_apply(bodies: Bodies, wake: wp.array(dtype=wp.uint32)):
    i = wp.tid()
    sleeps = wake[i] != wp.uint32(0)
    wake[i] = wp.uint32(0)
    if not sleeps:
        return
    f = bodies.info[i]
    bodies.info[i] = wp.vec4ui(f[0], f[1] | ASLEEP, f[2], f[3])
    v = bodies.vel[i]
    a = bodies.ang[i]
    bodies.vel[i] = wp.vec4(0.0, 0.0, 0.0, v[3])
    bodies.ang[i] = wp.vec4(0.0, 0.0, 0.0, a[3])
