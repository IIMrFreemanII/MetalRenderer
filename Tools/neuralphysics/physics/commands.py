"""The pile's commands on the port: what `PileScene.apply` does to the world before each step (the grab's start, move
and end; the shots; the blasts), as Warp kernels over every world of a batch, and `rollout`, which runs whole
episodes (`PileScene.record`: commands, row, step; a last row).

The commands are Swift's (NeuralPhysicsTrainer export-worlds writes `commands.grab` f32 [T,8] and `commands.events`
f32 [E,10]; layout.py loads them), so the one generator stays Swift's. A step's events run in the spec's order within
a world: a step's events are dealt into rounds (the k-th event of each world's step), a round is one launch (every
world in it has one event, so no two threads touch a body), a blast's launch one thread per body of its world.
Floats are operated on as Swift's `apply` does (a vec3 divided componentwise, a length a plain sum).
"""
import time

import numpy as np
import warp as wp

from . import wmath as m

wp.set_module_options(m.MODULE_OPTIONS)

GRAB_NONE, GRAB_START, GRAB_MOVE, GRAB_END = 0, 1, 2, 3


@wp.kernel
def grab_kernel(rows: wp.array(dtype=wp.int32), steps: int, cmd: wp.array(dtype=float), body_first: wp.array(dtype=wp.int32),
                pos: wp.array(dtype=wp.vec4), rot: wp.array(dtype=wp.vec4),
                target: wp.array(dtype=wp.vec4), anchor: wp.array(dtype=wp.vec4), body: wp.array(dtype=wp.uint32)):
    """One thread a world: the grab's command of its own step `rows[w]` (PileScene.apply's grab branches)."""
    w = wp.tid()
    step = rows[w]
    if step >= steps or step < 0:
        return
    o = (w * steps + step) * 8
    kind = int(cmd[o])
    if kind == 1:
        local = int(cmd[o + 1])
        a = wp.vec3(cmd[o + 2], cmd[o + 3], cmd[o + 4])
        i = body_first[w] + local
        held = m.xyz(pos[i]) + m.qrot(rot[i], a)
        target[w] = m.with_w(held, 1.0)
        anchor[w] = m.with_w(a, 0.0)
        body[w] = wp.uint32(local)
    elif kind == 2:
        t = target[w]
        target[w] = wp.vec4(t[0] + cmd[o + 5], t[1] + cmd[o + 6], t[2] + cmd[o + 7], t[3] + 0.0)
    elif kind == 3:
        t = target[w]
        target[w] = wp.vec4(t[0], t[1], t[2], 0.0)


@wp.kernel
def shot_kernel(round_events: wp.array(dtype=wp.int32), ev: wp.array(dtype=float), ev_world: wp.array(dtype=wp.int32),
                body_first: wp.array(dtype=wp.int32),
                pos: wp.array(dtype=wp.vec4), rot: wp.array(dtype=wp.vec4), vel: wp.array(dtype=wp.vec4),
                ang: wp.array(dtype=wp.vec4), ppos: wp.array(dtype=wp.vec4), prot: wp.array(dtype=wp.vec4),
                info: wp.array(dtype=wp.vec4ui)):
    """One thread an event of the round: a shot puts its ball at the origin and sends it off (a blast: nothing here)."""
    k = wp.tid()
    e = round_events[k]
    o = e * 10
    if int(ev[o + 1]) != 0:
        return
    i = body_first[ev_world[e]] + int(ev[o + 2])
    origin = wp.vec3(ev[o + 3], ev[o + 4], ev[o + 5])
    direction = wp.vec3(ev[o + 6], ev[o + 7], ev[o + 8])
    speed = ev[o + 9]
    f = info[i]
    info[i] = wp.vec4ui(f[0], f[1] & ~(m.DISABLED | m.ASLEEP), f[2], f[3])
    pos[i] = m.with_w(origin, pos[i][3])
    ppos[i] = m.with_w(origin, 0.0)
    prot[i] = rot[i]
    v = direction * speed
    vel[i] = m.with_w(v, vel[i][3])
    ang[i] = wp.vec4(0.0, 0.0, 0.0, ang[i][3])


@wp.kernel
def blast_kernel(round_events: wp.array(dtype=wp.int32), ev: wp.array(dtype=float), ev_world: wp.array(dtype=wp.int32),
                 body_first: wp.array(dtype=wp.int32), body_count: wp.array(dtype=wp.int32),
                 pos: wp.array(dtype=wp.vec4), vel: wp.array(dtype=wp.vec4), ppos: wp.array(dtype=wp.vec4),
                 inv: wp.array(dtype=wp.vec4), info: wp.array(dtype=wp.vec4ui)):
    """(event of the round, body of its world): a blast's push (PileScene.apply's blast branch)."""
    k, j = wp.tid()
    e = round_events[k]
    o = e * 10
    if int(ev[o + 1]) != 1:
        return
    w = ev_world[e]
    if j >= body_count[w]:
        return
    i = body_first[w] + j
    f = info[i]
    if (f[1] & (m.DISABLED | m.KINEMATIC)) != wp.uint32(0) or not (pos[i][3] > 0.0):
        return
    origin = wp.vec3(ev[o + 3], ev[o + 4], ev[o + 5])
    radius = ev[o + 6]
    push = ev[o + 7]
    away = m.xyz(pos[i]) - origin
    d = wp.length(away)
    reach = inv[i][3] * 0.5
    if not (d < radius + reach):
        return
    fall = wp.max(1.0 - wp.max(d - reach, 0.0) / radius, 0.0)
    dm = wp.max(d, 1.0e-4)
    u = wp.vec3(away[0] / dm, away[1] / dm, away[2] / dm) + wp.vec3(0.0, 0.35, 0.0)
    l = wp.length(u)
    dir = wp.vec3(0.0, 1.0, 0.0)
    if l > 1.0e-12:
        dir = wp.vec3(u[0] / l, u[1] / l, u[2] / l)
    dv = push * fall
    if not (dv > 0.0):
        return
    info[i] = wp.vec4ui(f[0], f[1] & ~m.ASLEEP, f[2], f[3])
    p = ppos[i]
    ppos[i] = wp.vec4(p[0], p[1], p[2], 0.0)
    v = vel[i]
    nv = wp.vec3(v[0], v[1], v[2]) + dir * dv
    vel[i] = m.with_w(nv, v[3])


def rounds(batch, step):
    """The step's events dealt into rounds: the k-th event (in file order) of each world is round k."""
    cache = batch.host.setdefault("rounds", {})
    if step in cache:
        return cache[step]
    ev = batch.host["events"]
    world = batch.host["event_world"]
    out, seen = [], {}
    for e in np.nonzero(ev[:, 0] == step)[0] if len(ev) else []:
        k = seen.get(int(world[e]), 0)
        seen[int(world[e])] = k + 1
        while len(out) <= k:
            out.append([])
        out[k].append(int(e))
    cache[step] = [wp.array(np.array(r, np.int32), dtype=wp.int32, device=batch.device) for r in out]
    return cache[step]


def rounds_at(batch, rows):
    """The events at each world's own row (`rows` [W]) dealt into rounds as `rounds` does: the k-th event (in file
    order) of each world is round k. Not cached (the rows change every call)."""
    ev = batch.host["events"]
    world = batch.host["event_world"]
    if not len(ev):
        return []
    hit = np.nonzero(ev[:, 0] == rows[world])[0]
    if not len(hit):
        return []
    order = np.argsort(world[hit], kind="stable")   # (file order kept within a world)
    hit = hit[order]
    hw = world[hit]
    first = np.r_[True, hw[1:] != hw[:-1]]
    start = np.maximum.accumulate(np.where(first, np.arange(len(hit)), 0))
    k = np.arange(len(hit)) - start
    return [wp.array(hit[k == r].astype(np.int32), dtype=wp.int32, device=batch.device) for r in range(int(k.max()) + 1)]


def _row_array(batch, rows):
    """The batch's device int32 [W] of each world's row (one array per batch, assigned in place)."""
    W = batch.counts["worlds"]
    host = batch.host
    if "row_array" not in host:
        host["row_array"] = wp.zeros(max(W, 1), dtype=wp.int32, device=batch.device)
        host["row_last"] = None
    last = host["row_last"]
    if last is None or not np.array_equal(last, rows):
        host["row_array"].assign(rows.astype(np.int32))
        host["row_last"] = rows.copy()
    return host["row_array"]


def apply(batch, rows):
    """Row `rows`' commands for every world: the grab, then the row's events in order. `rows` is an int (every world
    at that row) or an int array [W] (each world at its own)."""
    W = batch.counts["worlds"]
    dev = batch.device
    b = batch.b
    if np.ndim(rows) == 0:
        step = int(rows)
        arr = np.full(max(W, 1), step, np.int64)
        rds = rounds(batch, step)
    else:
        arr = np.asarray(rows, np.int64).reshape(-1)
        assert len(arr) == W, "one row per world"
        rds = rounds_at(batch, arr)
    if W and batch.cmd_steps:
        wp.launch(grab_kernel, dim=W, device=dev, inputs=[_row_array(batch, arr), batch.cmd_steps, batch.cmd_grab,
                                                          batch.body_first, b["pos"], b["rot"], batch.grab_target,
                                                          batch.grab_anchor, batch.grab_body])
    most = int(batch.host["body_count"].max()) if W else 0
    for r in rds:
        wp.launch(shot_kernel, dim=len(r), device=dev,
                  inputs=[r, batch.cmd_events, batch.cmd_event_world, batch.body_first, b["pos"], b["rot"], b["vel"],
                          b["ang"], b["ppos"], b["prot"], b["info"]])
        wp.launch(blast_kernel, dim=(len(r), most), device=dev,
                  inputs=[r, batch.cmd_events, batch.cmd_event_world, batch.body_first, batch.body_count, b["pos"],
                          b["vel"], b["ppos"], b["inv"], b["info"]])


def row(batch):
    """The batch's rows as an episode stores them: state [B,13] (position, rotation xyzw, velocity, angular), flags
    [B] (info.y), grab [W,8] (target xyz, held, anchor xyz, body)."""
    b = batch.b
    state = np.concatenate([b["pos"].numpy()[:, 0:3], b["rot"].numpy(), b["vel"].numpy()[:, 0:3],
                            b["ang"].numpy()[:, 0:3]], axis=1)
    grab = np.concatenate([batch.grab_target.numpy(), batch.grab_anchor.numpy()[:, 0:3],
                           batch.grab_body.numpy().astype(np.float32)[:, None]], axis=1)
    return state, b["info"].numpy()[:, 1].astype(np.uint32), grab


def rollout(batch, stepper, steps: int, start: int = 0):
    """`PileScene.record` on the port: for t in start..<start+steps: apply(t), take a row, step; then a last row.
    Returns (state [steps+1,B,13], flags [steps+1,B], grab [steps+1,W,8], seconds per step)."""
    states, flags, grabs = [], [], []
    clock = time.perf_counter()
    for t in range(start, start + steps):
        apply(batch, t)
        s, f, g = row(batch)
        states.append(s), flags.append(f), grabs.append(g)
        stepper.step()
    s, f, g = row(batch)
    states.append(s), flags.append(f), grabs.append(g)
    return np.stack(states), np.stack(flags), np.stack(grabs), (time.perf_counter() - clock) / max(steps, 1)
