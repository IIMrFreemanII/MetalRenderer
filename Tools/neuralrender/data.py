"""Training data: shards of a set in RAM, and batches of random rays with their reference pixels."""
from __future__ import annotations

import glob
import math
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F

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
        keep = None
        if split and set == "usual":
            keep = lambda meta: [i for i, seed in enumerate(meta[:, 0]) if rooms.split(int(seed)) == split]
        for path in paths:
            d = shards.read_shard(path, keep)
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


class DeviceSamples:
    """A set's samples as flat tensors on one device (structure of arrays: tokens f32 [N,24,32], mask f32 [N,24],
    image f16 [N,H,W,3]), so that a training step samples its rays and gathers its targets on the device: no CPU
    workers, no host-to-device copy per step. The full dataset (40k samples, about 15 GB) fits an L4 or an A100."""

    def __init__(self, samples: Samples, device: str, detail: bool = False):
        self.device = torch.device(device)
        self.tokens = torch.from_numpy(np.ascontiguousarray(samples.tokens, np.float32)).to(self.device)
        self.mask = torch.from_numpy(np.ascontiguousarray(samples.mask, np.float32)).to(self.device)
        self.image = torch.from_numpy(np.ascontiguousarray(samples.image, np.float16)).to(self.device)
        self.n, self.height, self.width = len(samples), samples.height, samples.width
        # with `detail`: each image's highlight-or-edge pixels (display.detail_masks), bool [N, H*W], and their count
        self.detail = None
        if detail:
            self.detail = torch.cat([detail_masks_torch(self.image[a:a + 512].float()).reshape(-1, self.height *
                                     self.width) for a in range(0, self.n, 512)])
            self.detail_count = self.detail.sum(1)

    def __len__(self) -> int:
        return self.n


def detail_masks_torch(linear: torch.Tensor, highlight: float = 0.1, edge: float = 0.04) -> torch.Tensor:
    """`display.detail_masks` on the device for linear images [N,H,W,3] -> highlight | edge, bool [N,H,W]."""
    x = linear.clamp(0.0, 1.0)
    x = torch.where(x <= 0.0031308, 12.92 * x, 1.055 * torch.pow(x.clamp(min=1e-12), 1.0 / 2.4) - 0.055)
    y = (x * torch.tensor([0.2126, 0.7152, 0.0722], device=x.device)).sum(-1)[:, None]      # [N,1,H,W]

    def window(v, r, sign):     # max (sign 1) or min (sign -1) of each (2r+1)^2 window, edges clamped
        return sign * F.max_pool2d(F.pad(sign * v, (r, r, r, r), mode="replicate"), 2 * r + 1, stride=1)

    hl = (y - window(window(y, 7, -1), 7, 1)) > highlight
    gy = torch.cat([y[:, :, 1:2] - y[:, :, 0:1], (y[:, :, 2:] - y[:, :, :-2]) / 2, y[:, :, -1:] - y[:, :, -2:-1]], 2)
    gx = torch.cat([y[..., 1:2] - y[..., 0:1], (y[..., 2:] - y[..., :-2]) / 2, y[..., -1:] - y[..., -2:-1]], 3)
    e = (torch.hypot(gx, gy) > edge).float()
    e = F.max_pool2d(F.pad(e, (1, 1, 1, 1)), 3, stride=1) > 0.5
    return (hl | e)[:, 0]


def device_rays(i: torch.Tensor, j: torch.Tensor, height: int, width: int, fov_y: float = rays.FOV_Y) -> torch.Tensor:
    """`rays.jittered` on the device: unit camera-space rays [..., 3] for continuous pixel coordinates (row i, col j),
    a pixel's centre at +0.5."""
    t = math.tan(math.radians(fov_y) / 2.0)
    x = (j / width * 2.0 - 1.0) * (t * width / height)
    y = (1.0 - i / height * 2.0) * t
    d = torch.stack([x, y, -torch.ones_like(x)], dim=-1)
    return d / d.norm(dim=-1, keepdim=True)


def sample_batch_device(ds: DeviceSamples, gen: torch.Generator, batch: int, rays_per: int, jitter: bool = True,
                        shuffle_tokens: bool = True, patch: int = 0, detail_frac: float = 0.0) -> dict[str, torch.Tensor]:
    """`sample_batch` on the device, the same distribution: `batch` random samples, `rays_per` random pixels each,
    rays through (i+u, j+u'), targets the pixels (i, j), token slots shuffled per sample. `pixels` [B,R,2] are (i, j).
    With `patch` > 0 the pixels are rays_per // patch^2 random squares of patch x patch pixels, each row-major.
    With `detail_frac` > 0 (needs `ds.detail`) that share of each image's pixels is drawn from its detail pixels and
    the rest uniformly; `weight` [B,R] is then each pixel's uniform density over the mixture's, so a weighted mean
    loss has the uniform loss's expectation, with more samples where the details are."""
    dev = ds.device
    index = torch.randint(0, ds.n, (batch,), generator=gen, device=dev)
    if patch:
        n = rays_per // (patch * patch)
        assert n >= 1, f"{rays_per} rays can't hold a {patch}x{patch} patch"
        rays_per = n * patch * patch
        i0 = torch.randint(0, ds.height - patch + 1, (batch, n, 1, 1), generator=gen, device=dev)
        j0 = torch.randint(0, ds.width - patch + 1, (batch, n, 1, 1), generator=gen, device=dev)
        k = torch.arange(patch, device=dev)
        i = (i0 + k[:, None]).expand(batch, n, patch, patch).reshape(batch, rays_per)
        j = (j0 + k[None, :]).expand(batch, n, patch, patch).reshape(batch, rays_per)
    elif detail_frac > 0:
        pixels = ds.height * ds.width
        k = int(round(rays_per * detail_frac))
        uniform = torch.randint(0, pixels, (batch, rays_per - k), generator=gen, device=dev)
        rows = ds.detail[index].float() + 1e-9          # an image without detail draws uniformly
        flat = torch.cat([uniform, torch.multinomial(rows, k, replacement=True, generator=gen)], 1)
        i, j = flat // ds.width, flat % ds.width
        count = ds.detail_count[index].clamp_min(1).float()[:, None]
        is_detail = torch.gather(ds.detail[index], 1, flat).float()
        f = k / rays_per
        weight = 1.0 / ((1.0 - f) + f * pixels * is_detail / count)
    else:
        i = torch.randint(0, ds.height, (batch, rays_per), generator=gen, device=dev)
        j = torch.randint(0, ds.width, (batch, rays_per), generator=gen, device=dev)
    if jitter:
        off = torch.rand((2, batch, rays_per), generator=gen, device=dev)
    else:
        off = torch.full((2, batch, rays_per), 0.5, device=dev)
    ray = device_rays(i + off[0], j + off[1], ds.height, ds.width)
    target = ds.image[index[:, None], i, j].float()
    tokens, mask = ds.tokens[index], ds.mask[index]
    if shuffle_tokens:
        perm = torch.argsort(torch.rand(mask.shape, generator=gen, device=dev), dim=1)
        tokens = torch.gather(tokens, 1, perm[:, :, None].expand_as(tokens))
        mask = torch.gather(mask, 1, perm)
    out = {"tokens": tokens, "mask": mask, "rays": ray, "target": target, "pixels": torch.stack([i, j], dim=-1)}
    if detail_frac > 0 and not patch:
        out["weight"] = weight
    return out
