"""A batch of pile worlds as one structure of arrays, from NeuralPhysicsTrainer `export-worlds` files.

Every world's bodies are in one set of arrays (body b of world w at `body_first[w] + b`), its statics likewise, and its
shapes, samples, SDF nodes, planes and baked grids in shared tables; the indices into those tables (a body's shape, a
shape's first sample or SDF, a node's grid or first plane, a grid's first cell) are made global when the batch is
built. Pair partner codes, links and entries stay world-local (physics/__init__.py). Pairs are 16 a body, contacts 4 a
pair: fixed capacities, allocated once.

GPUPhysicsBody's words (128 B): position (w inverse mass), rotation, velocity (w friction), angular (w restitution),
prevPosition (w the sleep timer, s), prevRotation, invInertia (w bounding radius), info (shape, flags, instance, joint).
"""
from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import warp as wp
from safetensors.numpy import load_file
from safetensors import safe_open

PAIRS, CONTACTS = 16, 4
SDF_KIND, HEIGHTFIELD_KIND = 0, 5          # GPUPhysicsShape.info.x
NODE_VOLUME, NODE_CELL = 6, 7              # PhysicsSDFNode.Kind


def f32(words: np.ndarray) -> np.ndarray:
    return np.ascontiguousarray(words).view(np.float32)


@dataclass
class World:
    """One worlds file, as written (numpy)."""
    name: str
    meta: dict
    t: dict

    @staticmethod
    def load(path) -> "World":
        path = Path(path).expanduser()
        with safe_open(str(path), framework="np") as f:
            meta = dict(f.metadata() or {})
        return World(path.stem, meta, load_file(str(path)))

    def rows(self, key, width):
        a = self.t.get(key)
        if a is None:
            return np.zeros((0, width), dtype=np.uint32)
        return a.reshape(-1, width)


def _body_arrays(words: np.ndarray, device) -> dict:
    """[n, 32] words -> the SoA fields as warp arrays."""
    fl = f32(words.astype(np.uint32))
    names = ["pos", "rot", "vel", "ang", "ppos", "prot", "inv"]
    out = {name: wp.array(np.ascontiguousarray(fl[:, 4 * k:4 * k + 4]), dtype=wp.vec4, device=device)
           for k, name in enumerate(names)}
    out["info"] = wp.array(np.ascontiguousarray(words[:, 28:32].astype(np.uint32)), dtype=wp.vec4ui, device=device)
    return out


def body_words(arrays: dict) -> np.ndarray:
    """The SoA fields back as [n, 32] words (what the engine's traces hold)."""
    parts = [arrays[k].numpy().view(np.uint32) for k in ["pos", "rot", "vel", "ang", "ppos", "prot", "inv"]]
    parts.append(arrays["info"].numpy().astype(np.uint32))
    return np.concatenate(parts, axis=1)


@dataclass
class Batch:
    worlds: list
    device: str
    counts: dict = field(default_factory=dict)

    @staticmethod
    def build(worlds: list[World], device=None) -> "Batch":
        device = device or wp.get_preferred_device()
        W = len(worlds)
        B = [int(w.rows("bodies", 32).shape[0]) for w in worlds]
        S = [int(w.rows("statics", 32).shape[0]) for w in worlds]
        K = [int(w.rows("shapes", 16).shape[0]) for w in worlds]
        N = [int(w.rows("samples", 4).shape[0]) for w in worlds]
        R = [int(w.t.get("sdf.ranges", np.zeros((0, 2))).reshape(-1, 2).shape[0]) for w in worlds]
        M = [int(w.t.get("sdf.nodes.i", np.zeros((0, 5))).reshape(-1, 5).shape[0]) for w in worlds]
        P = [int(w.t.get("sdf.planes", np.zeros((0, 4))).reshape(-1, 4).shape[0]) for w in worlds]
        V = [int(w.t.get("volumes.lo", np.zeros((0, 4))).reshape(-1, 4).shape[0]) for w in worlds]
        C = [int(w.t.get("volumes.cells", np.zeros(0)).reshape(-1).shape[0]) for w in worlds]

        def firsts(n):
            return np.concatenate([[0], np.cumsum(n)[:-1]]).astype(np.int64) if n else np.zeros(0, np.int64)

        bf, sf, kf, nf, rf, mf, pf, vf, cf = (firsts(x) for x in (B, S, K, N, R, M, P, V, C))

        bodies, statics, shapes, samples, ranges, nodes_f, nodes_i, planes = [], [], [], [], [], [], [], []
        vlo, vdims, vborder, cells, bounds, params = [], [], [], [], [], []
        for w, world in enumerate(worlds):
            b = world.rows("bodies", 32).astype(np.uint32).copy()
            b[:, 28] += np.uint32(kf[w])
            s = world.rows("statics", 32).astype(np.uint32).copy()
            s[:, 28] += np.uint32(kf[w])
            k = world.rows("shapes", 16).astype(np.uint32).copy()
            k[:, 13] += np.uint32(nf[w])                                     # info.y: the first sample
            sdf = k[:, 12] == SDF_KIND
            k[sdf, 15] += np.uint32(rf[w])                                   # info.w: its SDF
            hf = k[:, 12] == HEIGHTFIELD_KIND
            k[hf, 15] += np.uint32(nf[w])                                    # info.w: its heights' first word
            bodies.append(b), statics.append(s), shapes.append(k)
            samples.append(world.rows("samples", 4).view(np.float32) if world.t["samples"].dtype != np.float32
                           else world.t["samples"].reshape(-1, 4))
            r = world.t.get("sdf.ranges", np.zeros((0, 2), np.int32)).reshape(-1, 2).astype(np.int32).copy()
            r[:, 0] += mf[w]
            ranges.append(r)
            ni = world.t.get("sdf.nodes.i", np.zeros((0, 5), np.int32)).reshape(-1, 5).astype(np.int32).copy()
            ni[ni[:, 0] == NODE_VOLUME, 2] += vf[w]
            ni[ni[:, 0] == NODE_CELL, 2] += pf[w]
            nodes_i.append(ni)
            nodes_f.append(world.t.get("sdf.nodes.f", np.zeros((0, 13), np.float32)).reshape(-1, 13))
            planes.append(world.t.get("sdf.planes", np.zeros((0, 4), np.float32)).reshape(-1, 4))
            vlo.append(world.t.get("volumes.lo", np.zeros((0, 4), np.float32)).reshape(-1, 4))
            d = world.t.get("volumes.dims", np.zeros((0, 4), np.int32)).reshape(-1, 4).astype(np.int32).copy()
            d[:, 3] += cf[w]
            vdims.append(d)
            vborder.append(world.t.get("volumes.border", np.zeros(0, np.float32)).reshape(-1))
            cells.append(world.t.get("volumes.cells", np.zeros(0, np.float32)).reshape(-1))
            bounds.append(world.t.get("staticBounds", np.zeros((0, 8), np.float32)).reshape(-1, 8))
            params.append(world.t["params"].reshape(40).astype(np.uint32))

        def cat(parts, width, dtype):
            parts = [p for p in parts if p.size]
            return np.concatenate(parts).astype(dtype) if parts else np.zeros((0, width) if width else 0, dtype)

        self = Batch(worlds, str(device))
        n, ns = sum(B), sum(S)
        self.counts = {"worlds": W, "bodies": n, "statics": ns, "entries": n * PAIRS}
        dev = device
        self.body_first = wp.array(np.array(bf, np.int32), dtype=wp.int32, device=dev)
        self.body_count = wp.array(np.array(B, np.int32), dtype=wp.int32, device=dev)
        self.static_first = wp.array(np.array(sf, np.int32), dtype=wp.int32, device=dev)
        self.static_count = wp.array(np.array(S, np.int32), dtype=wp.int32, device=dev)
        self.world_of_body = wp.array(np.repeat(np.arange(W, dtype=np.int32), B), dtype=wp.int32, device=dev)
        self.host = {"body_first": np.array(bf), "body_count": np.array(B), "static_first": np.array(sf),
                     "static_count": np.array(S), "shape_first": np.array(kf)}

        self.b = _body_arrays(cat(bodies, 32, np.uint32), dev)
        self.s = _body_arrays(cat(statics, 32, np.uint32), dev)
        k = cat(shapes, 16, np.uint32)
        kfl = f32(k)
        self.shape_com_pos = wp.array(np.ascontiguousarray(kfl[:, 0:4]), dtype=wp.vec4, device=dev)
        self.shape_com_rot = wp.array(np.ascontiguousarray(kfl[:, 4:8]), dtype=wp.vec4, device=dev)
        self.shape_params = wp.array(np.ascontiguousarray(kfl[:, 8:12]), dtype=wp.vec4, device=dev)
        self.shape_info = wp.array(np.ascontiguousarray(k[:, 12:16]), dtype=wp.vec4ui, device=dev)
        self.samples = wp.array(cat(samples, 4, np.float32), dtype=wp.vec4, device=dev)
        self.sdf_ranges = wp.array(cat(ranges, 2, np.int32), dtype=wp.vec2i, device=dev)
        nf_all = cat(nodes_f, 13, np.float32)
        self.node_params = wp.array(np.ascontiguousarray(nf_all[:, 0:4]), dtype=wp.vec4, device=dev)
        self.node_position = wp.array(np.ascontiguousarray(nf_all[:, 4:7]), dtype=wp.vec3, device=dev)
        self.node_inverse = wp.array(np.ascontiguousarray(nf_all[:, 7:11]), dtype=wp.vec4, device=dev)
        self.node_scale_smooth = wp.array(np.ascontiguousarray(nf_all[:, 11:13]), dtype=wp.vec2, device=dev)
        ni_all = cat(nodes_i, 5, np.int32)
        self.node_kind_op = wp.array(np.ascontiguousarray(ni_all[:, 0:2]), dtype=wp.vec2i, device=dev)
        self.node_first_count = wp.array(np.ascontiguousarray(ni_all[:, 2:4]), dtype=wp.vec2i, device=dev)
        self.node_plain = wp.array(np.ascontiguousarray(ni_all[:, 4]), dtype=wp.int32, device=dev)
        self.planes = wp.array(cat(planes, 4, np.float32), dtype=wp.vec4, device=dev)
        self.volume_lo = wp.array(cat(vlo, 4, np.float32), dtype=wp.vec4, device=dev)
        self.volume_dims = wp.array(cat(vdims, 4, np.int32), dtype=wp.vec4i, device=dev)
        self.volume_border = wp.array(cat(vborder, 0, np.float32), dtype=float, device=dev)
        self.volume_cells = wp.array(cat(cells, 0, np.float32), dtype=float, device=dev)
        sb = cat(bounds, 8, np.float32)
        self.static_lo = wp.array(np.ascontiguousarray(sb[:, 0:3]), dtype=wp.vec3, device=dev)
        self.static_hi = wp.array(np.ascontiguousarray(sb[:, 4:7]), dtype=wp.vec3, device=dev)

        # Per world: GPUPhysicsParams' float rows (gravity: g, the substep's length; grid: cell, margin, top speed,
        # the step's length; sleep; rolling) and its substeps (softDamping.z).
        pw = np.stack(params) if params else np.zeros((0, 40), np.uint32)
        pf_ = f32(pw)
        self.gravity = wp.array(np.ascontiguousarray(pf_[:, 0:4]), dtype=wp.vec4, device=dev)
        self.grid = wp.array(np.ascontiguousarray(pf_[:, 8:12]), dtype=wp.vec4, device=dev)
        self.sleep = wp.array(np.ascontiguousarray(pf_[:, 12:16]), dtype=wp.vec4, device=dev)
        self.rolling = wp.array(np.ascontiguousarray(pf_[:, 28:32]), dtype=wp.vec4, device=dev)
        self.substeps = int(round(float(pf_[0, 38]))) if len(pf_) else 16
        assert all(int(round(float(x))) == self.substeps for x in pf_[:, 38]), "worlds of a batch step alike"

        # The grid: hashed by (world, cell) into a power of two of buckets, each its bodies in a run (count, scan, write).
        self.buckets = max(64, 1 << int(np.ceil(np.log2(max(2 * n, 1)))))
        self.bucket_count = wp.zeros(self.buckets, dtype=wp.int32, device=dev)
        self.bucket_start = wp.zeros(self.buckets, dtype=wp.int32, device=dev)
        self.bucket_fill = wp.zeros(self.buckets, dtype=wp.int32, device=dev)
        self.bucket_bodies = wp.zeros(max(n, 1), dtype=wp.int32, device=dev)
        self.body_bucket = wp.zeros(max(n, 1), dtype=wp.int32, device=dev)

        # Pairs, 16 a body (world-local codes), contacts 4 a pair; the step's scratch.
        e = n * PAIRS
        self.pair_count = wp.zeros(max(n, 1), dtype=wp.uint32, device=dev)
        self.pair_partner = wp.zeros(max(e, 1), dtype=wp.uint32, device=dev)
        self.pair_contacts = wp.zeros(max(e, 1), dtype=wp.uint32, device=dev)
        self.pair_link = wp.zeros(max(e, 1), dtype=wp.uint32, device=dev)
        self.pair_pad = wp.zeros(max(e, 1), dtype=wp.uint32, device=dev)
        c = e * CONTACTS
        self.c_normal = wp.zeros(max(c, 1), dtype=wp.vec4, device=dev)
        self.c_anchor_a = wp.zeros(max(c, 1), dtype=wp.vec4, device=dev)
        self.c_anchor_b = wp.zeros(max(c, 1), dtype=wp.vec4, device=dev)
        self.c_lambda = wp.zeros(max(c, 1), dtype=wp.vec4, device=dev)
        self.wake = wp.zeros(max(n, 1), dtype=wp.uint32, device=dev)
        self.start_pos = wp.zeros(max(n, 1), dtype=wp.vec4, device=dev)
        self.start_rot = wp.zeros(max(n, 1), dtype=wp.vec4, device=dev)
        # The colouring: live pairs (global entries), who won a round, the colours' lists.
        self.live_flag = wp.zeros(max(e, 1), dtype=wp.int32, device=dev)
        self.live_at = wp.zeros(max(e, 1), dtype=wp.int32, device=dev)
        self.live = wp.zeros(max(e, 1), dtype=wp.int32, device=dev)
        self.won = wp.zeros(max(e, 1), dtype=wp.int32, device=dev)
        self.colour_count = wp.zeros(33, dtype=wp.int32, device=dev)   # [32] the leftovers
        self.colour_fill = wp.zeros(33, dtype=wp.int32, device=dev)
        self.order = wp.zeros(max(e, 1), dtype=wp.int32, device=dev)
        # The held body per world (GPUPhysicsGrab: target (w = 1 held), anchor, body; world-local body).
        self.grab_target = wp.zeros(max(W, 1), dtype=wp.vec4, device=dev)
        self.grab_anchor = wp.zeros(max(W, 1), dtype=wp.vec4, device=dev)
        self.grab_body = wp.zeros(max(W, 1), dtype=wp.uint32, device=dev)

        # The pile's commands (physics/commands.py): per world T rows of the grab's (kind, body, anchor xyz, move xyz),
        # and every world's events in file order (step, kind, body, origin xyz, 4 more), each with its world.
        T = max([int(w.t["commands.grab"].shape[0]) for w in worlds if "commands.grab" in w.t] or [0])
        grabs = np.zeros((W, T, 8), np.float32)
        ev, ev_world = [], []
        for i, w in enumerate(worlds):
            if "commands.grab" in w.t:
                g = w.t["commands.grab"].reshape(-1, 8)
                grabs[i, :len(g)] = g
            e = w.t.get("commands.events", np.zeros((0, 10), np.float32)).reshape(-1, 10)
            ev.append(e.astype(np.float32))
            ev_world += [i] * len(e)
        events = np.concatenate(ev) if ev else np.zeros((0, 10), np.float32)
        self.cmd_steps = T
        self.cmd_grab = wp.array(np.ascontiguousarray(grabs.reshape(-1)), dtype=float, device=dev)
        self.cmd_events = wp.array(np.ascontiguousarray(events.reshape(-1)), dtype=float, device=dev)
        self.cmd_event_world = wp.array(np.array(ev_world, np.int32), dtype=wp.int32, device=dev)
        # Each body's constants [B_total, 16] (the worlds files', where every world has them), else None.
        self.constants = (np.concatenate([w.t["constants"].reshape(-1, 16).astype(np.float32) for w in worlds])
                          if worlds and all("constants" in w.t for w in worlds) else None)
        self.host["events"] = events
        self.host["event_world"] = np.array(ev_world, np.int32)
        return self

    # ------------------------------------------------------------ state in and out (traces' words)

    def body_words(self) -> np.ndarray:
        """Every body as GPUPhysicsBody words, its shape index world-local again (as the engine writes it)."""
        w = body_words(self.b)
        w[:, 28] -= np.repeat(self.host["shape_first"], self.host["body_count"]).astype(np.uint32)
        return w

    def set_bodies(self, words: np.ndarray) -> None:
        """Every body from GPUPhysicsBody words (world-local shape indices), all worlds' bodies in a row."""
        w = words.astype(np.uint32).copy()
        w[:, 28] += np.repeat(self.host["shape_first"], self.host["body_count"]).astype(np.uint32)
        arrays = _body_arrays(w, self.device)
        for k, a in arrays.items():
            wp.copy(self.b[k], a)

    def set_grabs(self, grabs: np.ndarray) -> None:
        """Per world the GPUPhysicsGrab words [W, 12]."""
        g = grabs.astype(np.uint32).reshape(-1, 12)
        fl = f32(g)
        self.grab_target.assign(np.ascontiguousarray(fl[:, 0:4]))
        self.grab_anchor.assign(np.ascontiguousarray(fl[:, 4:8]))
        self.grab_body.assign(np.ascontiguousarray(g[:, 8]))

    def load_rows(self, state: np.ndarray, flags: np.ndarray, grab: np.ndarray, previous: bool = True) -> None:
        """StepContacts.load for every world at once: state [B_total, 13] (position, rotation, velocity, angular),
        flags [B_total] (info.y), grab [W, 8] (target xyz, held, anchor xyz, body). Each .w stays; `previous` also
        sets the previous pose (Rollout.add: ppos = (position, 0), prot = rotation)."""
        x = np.asarray(state, np.float32).reshape(-1, 13)
        for key, lo in (("pos", 0), ("vel", 7), ("ang", 10)):
            a = self.b[key].numpy()
            a[:, 0:3] = x[:, lo:lo + 3]
            self.b[key].assign(a)
        rot = np.ascontiguousarray(x[:, 3:7])
        self.b["rot"].assign(rot)
        if previous:
            pp = np.zeros((len(x), 4), np.float32)
            pp[:, 0:3] = x[:, 0:3]
            self.b["ppos"].assign(pp)
            self.b["prot"].assign(rot)
        info = self.b["info"].numpy()
        info[:, 1] = np.asarray(flags, np.uint32).reshape(-1)
        self.b["info"].assign(info)
        g = np.asarray(grab, np.float32).reshape(-1, 8)
        self.grab_target.assign(np.ascontiguousarray(g[:, 0:4]))
        anchor = np.zeros((len(g), 4), np.float32)
        anchor[:, 0:3] = g[:, 4:7]
        self.grab_anchor.assign(anchor)
        self.grab_body.assign(np.ascontiguousarray(g[:, 7].astype(np.uint32)))
