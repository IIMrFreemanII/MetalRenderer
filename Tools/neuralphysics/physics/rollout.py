"""A network's rollout on the port: Sources/NeuralPhysics/Rollout.swift (`Rollout`, `Rollout.Track`) batched over every
world of a `layout.Batch`.

A step: begin (the broad and narrow phase, the contacts collected, the poses and grab captured into the window), the
graphs (features.py's math, `assemble`), the network's output, the moves (+ the grab's hold), the step's end, the next
row's commands, the velocity window advanced. The solver's step (`solver_step`) is the same with the solver's substeps
for the network's move: what the gate's graph fixtures are written by.

The window is per body: u(t-2), u(t-1), u(t) (the step velocity from the last row's pose to this row's, plus the row's
kicks; velocity xyz then angular xyz) and the poses at the last capture. Kernels do the per-body work; Python loops only
over worlds' arrays, never over bodies or pairs.
"""
import numpy as np
import torch
import warp as wp

import features
import features_torch
from . import commands, contacts
from . import solve
from .wmath import ASLEEP, MODULE_OPTIONS, len4, qconj, qmul, xyz

wp.set_module_options(MODULE_OPTIONS)

DT = float(np.float32(1.0 / 60))   # PhysicsWorld.stepLength


@wp.func
def step_velocity(x0: wp.vec3, x1: wp.vec3, dt: float) -> wp.vec3:
    """Features.swift stepVelocity: (x1 - x0) / dt."""
    d = x1 - x0
    return wp.vec3(d[0] / dt, d[1] / dt, d[2] / dt)


@wp.func
def step_angular(q0: wp.vec4, q1: wp.vec4, dt: float) -> wp.vec3:
    """Features.swift stepAngular: the world-space angular velocity turning q0 into q1 (the shorter way)."""
    d = qmul(q1, qconj(q0))
    if d[3] < 0.0:
        d = wp.vec4(-d[0], -d[1], -d[2], -d[3])
    v = xyz(d)
    s = wp.length(v)
    r = wp.vec3(0.0, 0.0, 0.0)
    if s > 1.0e-8:
        k = 2.0 * wp.atan2(s, d[3]) / dt
        u = wp.vec3(v[0] / s, v[1] / s, v[2] / s)
        r = wp.vec3(u[0] * k, u[1] * k, u[2] * k)
    else:
        t = 2.0 * v
        r = wp.vec3(t[0] / dt, t[1] / dt, t[2] / dt)
    return r


@wp.func
def integrate_turn(q: wp.vec4, w: wp.vec3, dt: float) -> wp.vec4:
    """Features.swift integrate's rotation: the turn of w over dt applied to q, normalised."""
    angle = wp.length(w) * dt
    turn = wp.vec4(w[0] * (dt / 2.0), w[1] * (dt / 2.0), w[2] * (dt / 2.0), 1.0)
    if angle > 1.0e-8:
        l = wp.length(w)
        s = wp.sin(angle / 2.0)
        turn = wp.vec4(w[0] / l * s, w[1] / l * s, w[2] / l * s, wp.cos(angle / 2.0))
    q1 = qmul(turn, q)
    l4 = len4(q1)
    return wp.vec4(q1[0] / l4, q1[1] / l4, q1[2] / l4, q1[3] / l4)


@wp.func
def finite3(v: wp.vec3) -> bool:
    return wp.isfinite(v[0]) and wp.isfinite(v[1]) and wp.isfinite(v[2])


@wp.func
def finite4(v: wp.vec4) -> bool:
    return wp.isfinite(v[0]) and wp.isfinite(v[1]) and wp.isfinite(v[2]) and wp.isfinite(v[3])


@wp.kernel
def capture_kernel(bodies: solve.Bodies, pos: wp.array(dtype=wp.vec3), rot: wp.array(dtype=wp.vec4)):
    """The step's start poses into the window (its state row 2)."""
    i = wp.tid()
    pos[i] = xyz(bodies.pos[i])
    rot[i] = bodies.rot[i]


@wp.kernel
def move_kernel(bodies: solve.Bodies, world_of: wp.array(dtype=wp.int32), u: wp.array3d(dtype=float),
                out: wp.array2d(dtype=float), moving: wp.array(dtype=float), spin: wp.array(dtype=float), dt: float,
                failed: wp.array(dtype=wp.int32)):
    """Rollout.moveBodies: a moving body stepped by the network's output (the change of u and of omega x its spin
    radius); one whose result isn't finite stays, and its world counts a failure."""
    i = wp.tid()
    if not (moving[i] > 0.0):
        return
    r = spin[i]
    v = wp.vec3(u[2, i, 0] + out[i, 0], u[2, i, 1] + out[i, 1], u[2, i, 2] + out[i, 2])
    w = wp.vec3(u[2, i, 3] + out[i, 3] / r, u[2, i, 4] + out[i, 4] / r, u[2, i, 5] + out[i, 5] / r)
    p = bodies.pos[i]
    x = xyz(p)
    q = bodies.rot[i]
    x1 = x + wp.vec3(v[0] * dt, v[1] * dt, v[2] * dt)
    q1 = integrate_turn(q, w, dt)
    if not (finite3(x1) and finite4(q1)):
        failed[world_of[i]] = 1
        return
    pp = bodies.ppos[i]
    bodies.ppos[i] = wp.vec4(x[0], x[1], x[2], pp[3])
    bodies.prot[i] = q
    bodies.pos[i] = wp.vec4(x1[0], x1[1], x1[2], p[3])
    bodies.rot[i] = q1
    vel = bodies.vel[i]
    bodies.vel[i] = wp.vec4(v[0], v[1], v[2], vel[3])
    ang = bodies.ang[i]
    bodies.ang[i] = wp.vec4(w[0], w[1], w[2], ang[3])
    f = bodies.info[i]
    if (f[1] & ASLEEP) != wp.uint32(0):   # (the held body, as the solver's integrate wakes it)
        bodies.info[i] = wp.vec4ui(f[0], f[1] & ~ASLEEP, f[2], f[3])
        bodies.ppos[i] = wp.vec4(x[0], x[1], x[2], 0.0)


@wp.kernel
def hold_kernel(bodies: solve.Bodies, worlds: solve.Worlds, moving: wp.array(dtype=float), dt: float, substeps: int,
                pulls: int, failed: wp.array(dtype=wp.int32), failures: wp.array(dtype=wp.int32)):
    """One thread a world: its failure counted; then Rollout.hold, the held body pulled to the target `substeps` times
    on the pose the move gave, its step velocities then found from where it ends (not if not finite)."""
    w = wp.tid()
    if failed[w] != 0:
        failures[w] += 1
        failed[w] = 0
    tg = worlds.grab_target[w]
    if pulls == 0 or not (tg[3] > 0.0):
        return
    local = int(worlds.grab_body[w])
    if local >= worlds.body_count[w]:
        return
    i = worlds.body_first[w] + local
    if not (moving[i] > 0.0):
        return
    b = solve.load(bodies, i)
    x0 = xyz(b.ppos)
    q0 = b.prot
    anchor = worlds.grab_anchor[w]
    for _ in range(substeps):
        b = solve.hold_once(b, tg, anchor)
    x1 = xyz(b.pos)
    q1 = b.rot
    if not (finite3(x1) and finite4(q1)):
        return
    v = step_velocity(x0, x1, dt)
    a = step_angular(q0, q1, dt)
    bodies.pos[i] = b.pos
    bodies.rot[i] = b.rot
    bodies.vel[i] = wp.vec4(v[0], v[1], v[2], b.vel[3])
    bodies.ang[i] = wp.vec4(a[0], a[1], a[2], b.ang[3])
    bodies.ppos[i] = b.ppos
    bodies.prot[i] = b.prot
    bodies.info[i] = b.info


@wp.kernel
def advance_kernel(bodies: solve.Bodies, world_of: wp.array(dtype=wp.int32), u: wp.array3d(dtype=float),
                   pos: wp.array(dtype=wp.vec3), rot: wp.array(dtype=wp.vec4), kick_world: wp.array(dtype=wp.int32),
                   vel0: wp.array(dtype=wp.vec4), ang0: wp.array(dtype=wp.vec4), dt: float):
    """Rollout.advanceVelocities: rows 1, 2 to 0, 1; row 2 the step velocities from the window's poses to the bodies
    now, plus the kicks (velocity now less before the row's commands) in a world that has events at the row."""
    i = wp.tid()
    for c in range(6):
        u[0, i, c] = u[1, i, c]
        u[1, i, c] = u[2, i, c]
    v = step_velocity(pos[i], xyz(bodies.pos[i]), dt)
    w = step_angular(rot[i], bodies.rot[i], dt)
    if kick_world[world_of[i]] != 0:
        v = v + (xyz(bodies.vel[i]) - xyz(vel0[i]))
        w = w + (xyz(bodies.ang[i]) - xyz(ang0[i]))
    for c in range(3):
        u[2, i, c] = v[c]
        u[2, i, 3 + c] = w[c]


class Rollout:
    def __init__(self, batch, stepper, model=None, normaliser=None, torch_device="cpu", pulls_grab=True,
                 device_graphs=False):
        self.batch = batch
        self.stepper = stepper
        self.model = model
        self.normaliser = normaliser
        self.scale = normaliser
        self.torch_device = torch_device
        self.pulls_grab = pulls_grab
        self.device_graphs = device_graphs
        self._dg = None
        if device_graphs and torch.device(torch_device) != torch.device(wp.device_to_torch(batch.device)):
            raise ValueError(f"device_graphs needs torch_device {torch_device!r} to be the batch's Warp device "
                             f"{str(batch.device)!r}")
        if device_graphs and wp.get_device(batch.device).is_cuda:
            # (Torch reads the Warp arrays in place and Warp the network's output: one stream orders them. Warp's own
            # stream isn't torch's, so Warp's launches on this device go on torch's current stream from here on.)
            wp.set_stream(wp.stream_from_torch(torch.cuda.current_stream(torch.device(torch_device))),
                          device=batch.device)
        if model is not None:
            model.to(torch_device)
            model.eval()
            self._mean = torch.tensor(normaliser["targetMean"], dtype=torch.float32, device=torch_device)
            self._std = torch.tensor(normaliser["targetStd"], dtype=torch.float32, device=torch_device)
        dev = batch.device
        n = batch.counts["bodies"]
        W = batch.counts["worlds"]
        self.rows = np.zeros(W, np.int64)
        self.window_u = wp.zeros((3, max(n, 1), 6), dtype=float, device=dev)
        self.window_pos = wp.zeros(max(n, 1), dtype=wp.vec3, device=dev)
        self.window_rot = wp.zeros(max(n, 1), dtype=wp.vec4, device=dev)
        self._failures = wp.zeros(max(W, 1), dtype=wp.int32, device=dev)
        self._failed = wp.zeros(max(W, 1), dtype=wp.int32, device=dev)
        self._out = wp.zeros((max(n, 1), 6), dtype=float, device=dev)
        self._moving = wp.zeros(max(n, 1), dtype=float, device=dev)
        self._vel0 = wp.zeros(max(n, 1), dtype=wp.vec4, device=dev)
        self._ang0 = wp.zeros(max(n, 1), dtype=wp.vec4, device=dev)
        self._no_kicks = wp.zeros(max(W, 1), dtype=wp.int32, device=dev)
        self._kicks = {}
        self._kick_flag = wp.zeros(max(W, 1), dtype=wp.int32, device=dev)
        self._world_np = np.repeat(np.arange(W), batch.host["body_count"])
        c = batch.constants
        assert c is not None, "the worlds files carry no constants"
        self._spin = wp.array(np.maximum(c[:, 12], np.float32(0.01)).astype(np.float32), dtype=float, device=dev)
        self._world_of = batch.world_of_body

    # ------------------------------------------------------------------ construction

    @classmethod
    def fresh(cls, batch, stepper, **kw) -> "Rollout":
        """The worlds as built, at row 0: the row's commands, the window's u rows each body's own velocity and angular
        velocity (Track.init)."""
        r = cls(batch, stepper, **kw)
        commands.apply(batch, 0)
        n = batch.counts["bodies"]
        u = np.zeros((3, max(n, 1), 6), np.float32)
        u[:, :n, 0:3] = batch.b["vel"].numpy()[None, :, 0:3]
        u[:, :n, 3:6] = batch.b["ang"].numpy()[None, :, 0:3]
        r.window_u.assign(u)
        r.rows[:] = 0
        return r

    @classmethod
    def from_rows(cls, batch, stepper, state, flags, grab, u, row, wake=False, **kw) -> "Rollout":
        """Rollout.add for every world: `load` into a new Rollout (`row` an int or an int array [W])."""
        r = cls(batch, stepper, **kw)
        r.load(state, flags, grab, u, row, wake)
        return r

    def load(self, state, flags, grab, u, rows, wake=False):
        """Rows loaded in place (no new buffers): the rows (state [B_total,13], flags [B_total], grab [W,8]) with the
        previous pose set; `wake` (a bool, or a bool array [W]): that world's sleepers woken where they lie, velocities
        zeroed; the window's u [3,B_total,6]; each world's row `rows` (an int or an int array [W])."""
        batch = self.batch
        W = batch.counts["worlds"]
        batch.load_rows(state, flags, grab, previous=True)
        n = batch.counts["bodies"]
        wake = np.broadcast_to(np.asarray(wake, bool), (W,))
        if n and wake.any():
            on = wake[self._world_np]
            info = batch.b["info"].numpy()
            asleep = ((info[:, 1] & 1) != 0) & on
            info[asleep, 1] &= ~np.uint32(1)
            batch.b["info"].assign(info)
            for key in ("vel", "ang"):
                a = batch.b[key].numpy()
                a[asleep, 0:3] = 0
                batch.b[key].assign(a)
        full = np.zeros((3, max(n, 1), 6), np.float32)
        full[:, :n] = np.asarray(u, np.float32).reshape(3, n, 6)
        self.window_u.assign(full)
        self.rows = np.broadcast_to(np.asarray(rows, np.int64), (W,)).copy()
        self._failures.zero_()
        self._failed.zero_()

    @property
    def row(self) -> int:
        """The one row of every world (raises if they differ)."""
        if not (self.rows == self.rows[0]).all():
            raise ValueError("the worlds are at different rows")
        return int(self.rows[0])

    # ------------------------------------------------------------------ the step's parts

    @property
    def failures(self) -> np.ndarray:
        return self._failures.numpy()[:self.batch.counts["worlds"]].copy()

    def begin(self) -> contacts.Collected:
        """The step's start on every world: its contacts collected and its poses into the window."""
        self.stepper.begin()
        c = contacts.collect(self.batch)
        n = self.batch.counts["bodies"]
        if n:
            wp.launch(capture_kernel, dim=n, device=self.batch.device,
                      inputs=[self.stepper.bodies, self.window_pos, self.window_rot])
        return c

    def graphs(self, collected, scale=None, targets=None) -> features.Graph:
        """Every world's graph (item step 2 of its window), as build_graphs builds them from rows."""
        if self.device_graphs:
            return self._device_graphs(collected, scale, targets)
        batch = self.batch
        n = batch.counts["bodies"]
        W = batch.counts["worlds"]
        bf, bc = batch.host["body_first"], batch.host["body_count"]
        u = self.window_u.numpy()[:, :n]
        hist = np.ascontiguousarray(np.concatenate([u[2], u[1], u[0]], axis=1))
        gt = batch.grab_target.numpy()[:W]
        ga = batch.grab_anchor.numpy()[:W]
        gb = batch.grab_body.numpy()[:W].astype(np.int64)
        held = np.zeros(n, bool)
        on = gt[:, 3] > 0
        held[bf[on] + gb[on]] = True
        pull = np.concatenate([gt[:, 0:3], gt[:, 3:4], ga[:, 0:3]], axis=1).astype(np.float32)
        starts = collected.pair_starts.numpy()[:W + 1].astype(np.int64)
        P = int(starts[-1])
        pb = collected.pair_bodies.numpy().reshape(-1, 2)[:P].astype(np.int64)
        pd = collected.pair_data.numpy()[:P * contacts.WIDTH].reshape(P, contacts.WIDTH)
        owner = np.repeat(np.arange(W), np.diff(starts))
        a = pb[:, 0] + bf[owner]
        b = np.where(pb[:, 1] >= 0, pb[:, 1] + bf[owner], pb[:, 1])
        cat = {
            "pos": self.window_pos.numpy()[:n], "quat": self.window_rot.numpy()[:n], "hist": hist,
            "flags": collected.flags.numpy()[:n],
            "target": np.zeros((n, 6), np.float32) if targets is None else np.asarray(targets, np.float32),
            "held": held, "const": batch.constants, "grabpull": np.repeat(pull, bc, axis=0),
            "gid": np.repeat(np.arange(W, dtype=np.int64), bc), "pair_a": a, "pair_b": b, "pair_data": pd,
        }
        node_starts = [int(x) for x in bf] + [n]
        return features.assemble(cat, node_starts, scale)

    def _device_cache(self):
        """What is fixed for the batch, on the device: constants, gid, node_starts, body_first, body_count."""
        if self._dg is None:
            batch = self.batch
            dev = torch.device(self.torch_device)
            n, W = batch.counts["bodies"], batch.counts["worlds"]
            bf = torch.as_tensor(np.asarray(batch.host["body_first"], np.int64), device=dev)
            bc = torch.as_tensor(np.asarray(batch.host["body_count"], np.int64), device=dev)
            self._dg = {
                "const": torch.as_tensor(np.ascontiguousarray(batch.constants, np.float32), device=dev),
                "gid": torch.repeat_interleave(torch.arange(W, dtype=torch.int64, device=dev), bc, output_size=n),
                "node_starts": torch.as_tensor([int(x) for x in batch.host["body_first"]] + [n], dtype=torch.int64,
                                               device=dev),
                "body_first": bf, "body_count": bc, "zeros": torch.zeros((n, 6), dtype=torch.float32, device=dev),
                "scale": {},
            }
        return self._dg

    def _device_graphs(self, collected, scale, targets) -> features.Graph:
        """`graphs` on the device: the Warp arrays as torch views (`wp.to_torch`), features_torch.assemble."""
        batch = self.batch
        dg = self._device_cache()
        dev = torch.device(self.torch_device)
        n, W = batch.counts["bodies"], batch.counts["worlds"]
        u = wp.to_torch(self.window_u)[:, :n]
        hist = torch.cat([u[2], u[1], u[0]], dim=1)
        gt = wp.to_torch(batch.grab_target)[:W]
        ga = wp.to_torch(batch.grab_anchor)[:W]
        gb = wp.to_torch(batch.grab_body.view(wp.int32))[:W].to(torch.int64)
        on = (gt[:, 3] > 0) & (gb < dg["body_count"])
        slot = torch.where(on, dg["body_first"] + gb, torch.full_like(gb, n))   # (not held: a spare slot)
        held = torch.zeros(n + 1, dtype=torch.bool, device=dev)
        held[slot] = True
        held = held[:n]
        pull = torch.cat([gt[:, 0:3], gt[:, 3:4], ga[:, 0:3]], dim=1)
        starts = wp.to_torch(collected.pair_starts)[:W + 1].to(torch.int64)
        P = int(collected.count)
        pb = wp.to_torch(collected.pair_bodies)[:P].to(torch.int64)
        pd = wp.to_torch(collected.pair_data)[:P * contacts.WIDTH].reshape(P, contacts.WIDTH)
        owner = torch.repeat_interleave(torch.arange(W, dtype=torch.int64, device=dev), starts[1:] - starts[:-1],
                                        output_size=P)
        first = dg["body_first"][owner]
        a = pb[:, 0] + first
        b = torch.where(pb[:, 1] >= 0, pb[:, 1] + first, pb[:, 1])
        if targets is None:
            target = dg["zeros"]
        else:
            target = torch.as_tensor(targets, dtype=torch.float32).to(dev)
        cat = {
            "pos": wp.to_torch(self.window_pos)[:n], "quat": wp.to_torch(self.window_rot)[:n], "hist": hist,
            "flags": wp.to_torch(collected.flags.view(wp.int32))[:n], "target": target, "held": held,
            "const": dg["const"], "grabpull": pull[dg["gid"]], "gid": dg["gid"], "pair_a": a, "pair_b": b,
            "pair_data": pd,
        }
        if scale is not None and not isinstance(scale, features_torch.Scale):
            key = id(scale)
            if key not in dg["scale"]:
                dg["scale"][key] = (scale, features_torch.Scale(scale, dev))   # (keeps the dict alive: id stays unique)
            scale = dg["scale"][key][1]
        return features_torch.assemble(cat, dg["node_starts"], scale)

    def predict(self, graph):
        """The network's output, unscaled: [N, 6], the change of step velocity (m/s) and of step angular velocity times
        the spin radius (m/s). Zeros, with no call, if nobody moves. With `device_graphs`: a torch tensor on the device,
        the network always run (zero rows of the non-moving don't matter: the move skips them)."""
        if self.device_graphs:
            from train import forward
            with torch.no_grad():
                return forward(self.model, graph) * self._std + self._mean
        N = graph.nodes.shape[0]
        if not bool((graph.moving > 0).any()):
            return np.zeros((N, 6), np.float32)
        from train import forward
        with torch.no_grad():
            out = forward(self.model, graph.to(self.torch_device))
            out = out * self._std + self._mean
        return out.cpu().numpy()

    def move(self, out, moving):
        """Track.move for every world: the moving bodies stepped by `out` [N,6], then the held bodies pulled."""
        batch = self.batch
        n = batch.counts["bodies"]
        if not n:
            return
        dev = batch.device
        if isinstance(out, torch.Tensor):
            wp.copy(self._out, wp.from_torch(out.to(torch.float32).contiguous().reshape(n, 6)))
        else:
            self._out.assign(np.ascontiguousarray(out, dtype=np.float32).reshape(n, 6))
        if isinstance(moving, torch.Tensor):
            wp.copy(self._moving, wp.from_torch(moving.to(torch.float32).contiguous().reshape(n)))
        else:
            self._moving.assign(np.ascontiguousarray(moving, dtype=np.float32).reshape(n))
        wp.launch(move_kernel, dim=n, device=dev,
                  inputs=[self.stepper.bodies, self._world_of, self.window_u, self._out, self._moving, self._spin, DT,
                          self._failed])
        wp.launch(hold_kernel, dim=batch.counts["worlds"], device=dev,
                  inputs=[self.stepper.bodies, self.stepper.worlds, self._moving, DT, batch.substeps,
                          1 if self.pulls_grab else 0, self._failed, self._failures])

    def _kick_worlds(self, rows):
        """(per-world flags of the worlds with events at their row, or None)."""
        ev, world = self.batch.host["events"], self.batch.host["event_world"]
        if not len(ev):
            return None
        if (rows == rows[0]).all():
            row = int(rows[0])
            if row not in self._kicks:
                hit = world[ev[:, 0] == row]
                if len(hit):
                    flag = np.zeros(max(self.batch.counts["worlds"], 1), np.int32)
                    flag[hit] = 1
                    self._kicks[row] = wp.array(flag, dtype=wp.int32, device=self.batch.device)
                else:
                    self._kicks[row] = None
            return self._kicks[row]
        hit = world[ev[:, 0] == rows[world]]
        if not len(hit):
            return None
        flag = np.zeros(max(self.batch.counts["worlds"], 1), np.int32)
        flag[hit] = 1
        self._kick_flag.assign(flag)
        return self._kick_flag

    def finish(self):
        """The step's end: who sleeps, the next row, its commands (velocities taken before them for the kicks), the
        velocity window advanced."""
        batch = self.batch
        self.stepper.end()
        self.rows += 1
        n = batch.counts["bodies"]
        kicks = self._kick_worlds(self.rows)
        if kicks is not None:
            wp.copy(self._vel0, batch.b["vel"])
            wp.copy(self._ang0, batch.b["ang"])
        commands.apply(batch, self.rows)
        if n:
            wp.launch(advance_kernel, dim=n, device=batch.device,
                      inputs=[self.stepper.bodies, self._world_of, self.window_u, self.window_pos, self.window_rot,
                              self._no_kicks if kicks is None else kicks, self._vel0, self._ang0, DT])

    def step(self):
        """A network step."""
        c = self.begin()
        g = self.graphs(c, scale=self.scale)
        out = self.predict(g)
        self.move(out, g.moving if self.device_graphs else g.moving.numpy())
        self.finish()

    def solver_step(self, hook=None):
        """A solver step: begin (capture), `hook(self, collected)` (the gate's graphs), the solver's substeps, finish."""
        c = self.begin()
        if hook is not None:
            hook(self, c)
        self.stepper.solve()
        self.finish()
