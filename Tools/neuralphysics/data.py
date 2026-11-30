"""A dataset folder (Sources/NeuralPhysics/Dataset.swift's layout) as memory-mapped flat arrays.

    index.json                       splits, seeds, far flags
    episodes/<seed>.safetensors      state [T+1,B,13], flags [T+1,B], grab [T+1,8], kicks [K,8], seed, info
    contacts/<seed>.safetensors      pairStarts [T+1], pairBodies [P,2], pairData [P,11], flags [T,B], info
    constants/<seed>.safetensors     constants [B,16], info

No per-body Python objects: an episode is a few arrays (numpy memmaps of the files), its step velocities and targets
are found once (`Episode.motion`, as `EpisodeMotion`), and contacts are ranges into shared pair arrays.
"""
from __future__ import annotations

import json
import struct
from collections import OrderedDict
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

STATE_WIDTH, GRAB_WIDTH, KICK_WIDTH, PAIR_WIDTH, CONSTANTS_WIDTH = 13, 8, 8, 11, 16
STEP_LENGTH = np.float32(1.0 / 60)
MAX_CONTACTS = 4
POOL_SIZE = 48  # BatchLoader.poolSize
SWAP_EVERY = 2  # BatchLoader.swapEvery

_DTYPES = {"F32": np.float32, "U32": np.uint32, "I32": np.int32, "U64": np.uint64, "F16": np.float16,
           "I64": np.int64, "U8": np.uint8}


def read_safetensors(path):
    """(arrays, metadata): every tensor as a read-only numpy memmap (a copy for an empty one), and the metadata."""
    path = Path(path)
    with open(path, "rb") as f:
        (length,) = struct.unpack("<Q", f.read(8))
        header = json.loads(f.read(length))
    base = 8 + length
    meta = header.pop("__metadata__", {})
    arrays = {}
    for name, entry in header.items():
        dtype = np.dtype(_DTYPES[entry["dtype"]])
        lo, hi = entry["data_offsets"]
        shape = tuple(entry["shape"])
        if hi == lo:
            arrays[name] = np.zeros(shape, dtype)
        else:
            arrays[name] = np.memmap(path, dtype=dtype, mode="r", offset=base + lo, shape=shape)
    return arrays, meta


def _quat_mul(a, b):
    """Hamilton product, xyzw."""
    ax, ay, az, aw = a[..., 0], a[..., 1], a[..., 2], a[..., 3]
    bx, by, bz, bw = b[..., 0], b[..., 1], b[..., 2], b[..., 3]
    return np.stack([aw * bx + bw * ax + (ay * bz - az * by),
                     aw * by + bw * ay + (az * bx - ax * bz),
                     aw * bz + bw * az + (ax * by - ay * bx),
                     aw * bw - (ax * bx + ay * by + az * bz)], axis=-1)


def step_velocity(x0, x1, dt=STEP_LENGTH):
    return (x1 - x0) / dt


def step_angular(q0, q1, dt=STEP_LENGTH):
    """World angular velocity turning q0 into q1 over a step (the shorter way): 2 log(q1 q0*) / dt."""
    conj = q0 * np.array([-1, -1, -1, 1], dtype=np.float32)
    d = _quat_mul(q1, conj)
    d = np.where(d[..., 3:4] < 0, -d, d)
    v, w = d[..., :3], d[..., 3]
    s = np.sqrt((v * v).sum(-1))
    big = s > np.float32(1e-8)
    safe = np.where(big, s, np.float32(1))
    scale = np.where(big, np.float32(2) * np.arctan2(s, w) / dt / safe, np.float32(2) / dt)
    return (v * scale[..., None]).astype(np.float32)


@dataclass
class Episode:
    seed: int
    state: np.ndarray   # [T+1, B, 13] position, rotation xyzw, velocity, angular
    flags: np.ndarray   # [T+1, B]
    grab: np.ndarray    # [T+1, 8] target xyz, held, anchor xyz, body
    kicks: np.ndarray   # [K, 8] step, body, dv xyz, dw xyz, 0
    _motion: tuple | None = field(default=None, repr=False)

    @property
    def steps(self):
        return self.state.shape[0] - 1

    @property
    def bodies(self):
        return self.state.shape[1]

    @property
    def motion(self):
        """(u [T+1,B,6], targets [T,B,6]) as `EpisodeMotion`: u(t), w(t) the step velocity from row t-1 plus row t's
        kicks (row 0: the solver's own); targets[t] = u~(t+1) - u(t) (m/s, rad/s), before the next row's kicks."""
        if self._motion is None:
            x = np.asarray(self.state)
            T, B = self.steps, self.bodies
            u = np.zeros((T + 1, B, 6), np.float32)
            u[0] = x[0, :, 7:13]
            raw = np.zeros((T, B, 6), np.float32)  # the step velocities of rows 1...T, no kicks
            if T > 0:
                raw[..., :3] = step_velocity(x[:-1, :, 0:3], x[1:, :, 0:3])
                raw[..., 3:] = step_angular(x[:-1, :, 3:7], x[1:, :, 3:7])
            u[1:] = raw
            k = np.asarray(self.kicks)
            if k.shape[0]:
                rows = k[:, 0].astype(np.int64)
                keep = (rows >= 1) & (rows <= T)
                np.add.at(u, (rows[keep], k[keep, 1].astype(np.int64)), k[keep, 2:8])
            # (the target of step t-1 ends at row t's step velocity, before the kicks of row t, and starts at u(t-1))
            targets = np.zeros((T, B, 6), np.float32)
            if T > 0:
                targets[:] = raw - u[:-1]
            self._motion = (u, targets)
        return self._motion


@dataclass
class Contacts:
    pair_starts: np.ndarray   # [T+1] int32
    pair_bodies: np.ndarray   # [P,2] int32: A, B (B < 0: static -1 - B)
    pair_data: np.ndarray     # [P,11] separation, normal xyz, A's point xyz, B's point xyz, count
    flags: np.ndarray         # [T,B] uint32: info.y after waking

    @property
    def steps(self):
        return self.pair_starts.shape[0] - 1


class Dataset:
    """A dataset folder's episodes, contacts and constants, memory-mapped. The `keep` most recently used seeds stay
    open (their maps and their episodes' motion); older ones are dropped, so a long run's memory stays that of the
    sampler's pool (POOL_SIZE), not of every episode it ever visited."""

    def __init__(self, root, keep=2 * POOL_SIZE):
        self.root = Path(root).expanduser()
        index = json.loads((self.root / "index.json").read_text())
        self.index = index
        self.entries = {e["seed"]: e for e in index["episodes"]}
        self._cache = {}
        self._recent: OrderedDict = OrderedDict()
        self.keep = keep

    def _touch(self, seed):
        self._recent[seed] = None
        self._recent.move_to_end(seed)
        while len(self._recent) > self.keep:
            old, _ = self._recent.popitem(last=False)
            self.forget(old)

    def seeds(self, split=None, far=False):
        """The seeds of a split ('train', 'val', 'test'; None: all), in the order written. `far` False: the usual
        episodes, True: the far ones, None: every one."""
        return [e["seed"] for e in self.index["episodes"]
                if (far is None or e["far"] == far) and (split is None or e["split"] == split)]

    def is_far(self, seed):
        return self.entries[seed]["far"]

    def _arrays(self, kind, seed):
        self._touch(seed)
        key = (kind, seed)
        if key not in self._cache:
            self._cache[key] = read_safetensors(self.root / kind / f"{seed}.safetensors")
        return self._cache[key]

    def episode(self, seed) -> Episode:
        """The same Episode object for a seed until `forget`: its motion (every row's step velocities and targets) is
        worked out once per episode, not once per batch that picks it."""
        key = ("episode", seed)
        self._touch(seed)
        if key not in self._cache:
            a, _ = self._arrays("episodes", seed)
            self._cache[key] = Episode(int(a["seed"][0]), a["state"], a["flags"], a["grab"], a["kicks"])
        return self._cache[key]

    def contacts(self, seed) -> Contacts:
        a, _ = self._arrays("contacts", seed)
        return Contacts(a["pairStarts"], a["pairBodies"], a["pairData"], a["flags"])

    def constants(self, seed) -> np.ndarray:
        """[B,16] float32: kind 3, extents 3, log mass, log moments 3, friction, restitution, radius, 3 zeros."""
        a, _ = self._arrays("constants", seed)
        return a["constants"]

    def forget(self, seed):
        for kind in ("episodes", "contacts", "constants", "episode"):
            self._cache.pop((kind, seed), None)
        self._recent.pop(seed, None)


class Sampler:
    """Picks (seed, step) as `BatchLoader` does: a pool of POOL_SIZE distinct episodes of the split, a uniform episode
    of the pool and a uniform step of it; the pool swaps one random member for another of the split not in it every
    SWAP_EVERY batches. (The draws come from numpy's generator, not SplitMix64: the same distribution, not the same
    picks.)"""

    def __init__(self, dataset: Dataset, split="train", graphs=16, seed=1, far=False):
        self.dataset = dataset
        self.graphs = graphs
        self.seeds = dataset.seeds(split, far)
        if not self.seeds:
            raise ValueError(f"no episodes in split {split}")
        self.rng = np.random.default_rng(seed)
        self.pool: list = []
        self.built = 0

    def pick(self):
        if not self.pool:
            chosen = set()
            while len(self.pool) < min(POOL_SIZE, len(self.seeds)):
                s = self.seeds[self.rng.integers(len(self.seeds))]
                if s not in chosen:
                    chosen.add(s)
                    self.pool.append(s)
        seed = self.pool[self.rng.integers(len(self.pool))]
        steps = max(self.dataset.entries[seed]["steps"], 1)
        return seed, int(self.rng.integers(steps)), int(self.rng.integers(2**63))

    def swap_one(self):
        if len(self.seeds) <= len(self.pool) or not self.pool:
            return
        while True:
            s = self.seeds[self.rng.integers(len(self.seeds))]
            if s not in self.pool:
                break
        self.pool[self.rng.integers(len(self.pool))] = s

    def next_picks(self, count=None):
        """The next batch's [(seed, step, noise_seed)]."""
        self.built += 1
        if self.pool and self.built % SWAP_EVERY == 0:
            self.swap_one()
        return [self.pick() for _ in range(count or self.graphs)]


def normaliser_from_metadata(path):
    """The normaliser dict of a weights file (or a fixtures file) from its metadata."""
    _, meta = read_safetensors(path)
    return json.loads(meta["normaliser"])


def fit_normaliser(dataset: Dataset, split="train", graphs=256, graphs_per_batch=16, seed=1, far=False):
    """`Normaliser.fit` over `graphs` noise-free, unscaled graphs picked as `BatchLoader.fitNormaliser` does: every
    node and every edge, the targets of moving nodes only; mean and std in float64 (std = sqrt(max(E[x^2]-m^2, 0)), 1
    where under 1e-6)."""
    from features import build_graphs  # (features doesn't import data)

    sampler = Sampler(dataset, split, graphs_per_batch, seed, far)
    acc = {k: [np.zeros(w, np.float64), np.zeros(w, np.float64), 0.0] for k, w in
           (("node", 41), ("edge", 19), ("target", 6))}

    def add(key, rows):
        s = acc[key]
        rows = rows.astype(np.float64)
        s[0] += rows.sum(0)
        s[1] += (rows * rows).sum(0)
        s[2] += rows.shape[0]

    made = 0
    while made < graphs:
        if sampler.pool and made > 0:
            sampler.swap_one()
        n = min(graphs_per_batch, graphs - made)
        picks = [sampler.pick() for _ in range(n)]
        keys = sorted({p[0] for p in picks})
        g = build_graphs({k: dataset.episode(k) for k in keys}, {k: dataset.contacts(k) for k in keys},
                         {k: dataset.constants(k) for k in keys}, [(p[0], p[1]) for p in picks], scale=None)
        add("node", g.nodes.numpy())
        add("edge", g.edges.numpy())
        add("target", g.targets.numpy()[g.moving.numpy() > 0])
        made += n
    out = {}
    for key, name in (("node", "node"), ("edge", "edge"), ("target", "target")):
        total, squares, n = acc[key]
        w = total.shape[0]
        if n == 0:
            mean, std = np.zeros(w), np.ones(w)
        else:
            mean = total / n
            std = np.sqrt(np.maximum(squares / n - mean * mean, 0))
            std = np.where(std < 1e-6, 1.0, std)
        out[f"{name}Mean"] = [float(np.float32(v)) for v in mean]
        out[f"{name}Std"] = [float(np.float32(v)) for v in std]
    return out
