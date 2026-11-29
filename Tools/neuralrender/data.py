"""Training data: shards of a set in RAM, and batches of random rays with their reference pixels."""
from __future__ import annotations

import glob
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import torch

import rays
import rooms
import shards


@dataclass
class Samples:
    """The samples of one set: tokens f32 [N,24,32], mask [N,24], image f16 [N,H,W,3], meta [N,4], objects [N]."""
    set: str
    tokens: np.ndarray
    mask: np.ndarray
    image: np.ndarray
    meta: np.ndarray
    objects: np.ndarray

    def __len__(self) -> int:
        return len(self.tokens)

    @property
    def height(self) -> int:
        return self.image.shape[1]

    @property
    def width(self) -> int:
        return self.image.shape[2]

    def subset(self, index) -> "Samples":
        index = np.asarray(index, dtype=np.int64)
        return Samples(self.set, self.tokens[index], self.mask[index], self.image[index], self.meta[index],
                       self.objects[index])

    def first(self, n: int) -> "Samples":
        return self.subset(np.arange(min(n, len(self))))

    def select(self, split: str) -> "Samples":
        """The samples of a split (by room seed). `crowded` and `lights` have no split: all samples."""
        if self.set != "usual":
            return self
        keep = [i for i, s in enumerate(self.meta[:, 0]) if rooms.split(int(s)) == split]
        return self.subset(keep)

    @staticmethod
    def load(root, name: str, set: str, max_shards: int | None = None, split: str | None = None) -> "Samples":
        """All shards of `ROOT/data/<name>/<set>` (the first `max_shards`), keeping only `split` if given."""
        paths = sorted(glob.glob(str(Path(root) / "data" / name / set / "shard-*.safetensors")))
        if max_shards is not None:
            paths = paths[:max_shards]
        parts = []
        for path in paths:
            d = shards.read_shard(path)
            counts = {s.seed: len(s.objects) for s in shards.read_specs(path)}
            objects = np.array([counts[int(m[0])] for m in d["meta"]], dtype=np.int64)
            part = Samples(set, d["tokens"], d["mask"], d["image"], d["meta"], objects)
            parts.append(part.select(split) if split else part)
        if not parts:
            return Samples(set, np.zeros((0, 24, 32), np.float32), np.zeros((0, 24), np.float32),
                           np.zeros((0, 0, 0, 3), np.float16), np.zeros((0, 4), np.int64), np.zeros(0, np.int64))
        cat = lambda f: np.concatenate([f(p) for p in parts])
        return Samples(set, cat(lambda p: p.tokens), cat(lambda p: p.mask), cat(lambda p: p.image),
                       cat(lambda p: p.meta), cat(lambda p: p.objects))


def sample_batch(samples: Samples, rng: np.random.Generator, batch: int, rays_per: int, jitter: bool = True,
                 shuffle_tokens: bool = True) -> dict[str, np.ndarray]:
    """`batch` random samples, `rays_per` random pixels each. Rays go through (i+u, j+u') with u, u' in [0,1)
    (or +0.5 without jitter); the target is the pixel (i, j). `pixels` [B,R,2] are the chosen (i, j)."""
    h, w = samples.height, samples.width
    index = rng.integers(0, len(samples), batch)
    pix = np.stack([rng.integers(0, h, (batch, rays_per)), rng.integers(0, w, (batch, rays_per))], axis=-1)
    offset = rng.random((batch, rays_per, 2)) if jitter else np.full((batch, rays_per, 2), 0.5)
    ray = rays.jittered(w, h, rays.FOV_Y, (pix + offset).reshape(-1, 2)).reshape(batch, rays_per, 3)
    target = samples.image[index[:, None], pix[..., 0], pix[..., 1]].astype(np.float32)
    tokens, mask = samples.tokens[index], samples.mask[index]
    if shuffle_tokens:
        perm = np.argsort(rng.random(mask.shape), axis=1)
        tokens = np.take_along_axis(tokens, perm[:, :, None], axis=1)
        mask = np.take_along_axis(mask, perm, axis=1)
    return {"tokens": np.ascontiguousarray(tokens, np.float32), "mask": np.ascontiguousarray(mask, np.float32),
            "rays": ray, "target": target, "pixels": pix}


class BatchStream(torch.utils.data.IterableDataset):
    """An endless stream of batches as torch tensors (no `pixels`), seeded per worker with `seed + worker_id`.
    Use it with `DataLoader(stream, batch_size=None, num_workers=n)`."""

    def __init__(self, samples: Samples, batch: int, rays_per: int, seed: int = 0, jitter: bool = True):
        self.samples, self.batch, self.rays_per, self.seed, self.jitter = samples, batch, rays_per, seed, jitter

    def __iter__(self):
        info = torch.utils.data.get_worker_info()
        rng = np.random.default_rng(self.seed + (info.id if info else 0))
        while True:
            b = sample_batch(self.samples, rng, self.batch, self.rays_per, self.jitter)
            yield {k: torch.from_numpy(v) for k, v in b.items() if k != "pixels"}
