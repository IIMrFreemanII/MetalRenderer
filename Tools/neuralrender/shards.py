"""Shards: 256 samples (64 rooms x 4 views, room-major) as safetensors plus a specs JSONL beside them."""
from __future__ import annotations

import os
import re
from pathlib import Path

import numpy as np
from safetensors import safe_open
from safetensors.numpy import load_file, save_file

import rooms

ROOMS_PER_SHARD, SAMPLES_PER_SHARD = 64, 256


def shard_path(root, name: str, set: str, index: int) -> Path:
    """`<root>/<name>/<set>/shard-<index:05d>.safetensors`."""
    return Path(root) / name / set / f"shard-{index:05d}.safetensors"


def rooms_of_shard(index: int) -> range:
    """Room seeds in shard `index`: 64 i ..< 64 (i + 1). Sample row of room r, view v is 4 (r - first) + v."""
    return range(ROOMS_PER_SHARD * index, ROOMS_PER_SHARD * (index + 1))


def _specs_path(path: Path) -> Path:
    m = re.fullmatch(r"shard-(\d+)\.safetensors", Path(path).name)
    if not m:
        raise ValueError(f"not a shard path: {path}")
    return Path(path).with_name(f"specs-{int(m.group(1)):05d}.jsonl")


def write_shard(path, tokens: np.ndarray, mask: np.ndarray, image: np.ndarray, meta: np.ndarray,
                specs: list[rooms.RoomSpec]) -> None:
    """Write specs, then the shard, each to `.tmp` and renamed; a present shard means it is complete."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    n = len(tokens)
    assert mask.shape == (n, 24) and image.shape[0] == n and meta.shape == (n, 4), "shard arrays disagree"
    tensors = {
        "tokens": np.ascontiguousarray(tokens, np.float32),
        "mask": np.ascontiguousarray(mask, np.float32),
        "image": np.ascontiguousarray(image, np.float16),
        "meta": np.ascontiguousarray(meta, np.int64),
    }
    sp = _specs_path(path)
    sp_tmp = sp.with_name(sp.name + ".tmp")
    sp_tmp.write_text("".join(rooms.to_json(s) + "\n" for s in specs))
    os.replace(sp_tmp, sp)
    tmp = path.with_name(path.name + ".tmp")
    save_file(tensors, str(tmp))
    os.replace(tmp, path)


def read_shard(path, keep=None) -> dict[str, np.ndarray]:
    """tokens, mask, image (f16), meta from a shard. `keep(meta) -> row indices` reads only those rows, in runs of
    consecutive rows (a split's 5% of a shard then costs 5% of its bytes, not all of them)."""
    if keep is None:
        return load_file(str(path))
    with safe_open(str(path), framework="np") as f:
        rows = np.asarray(keep(f.get_tensor("meta")), np.int64)
        if len(rows) == 0:
            return {k: f.get_slice(k)[0:0] for k in f.keys()}
        breaks = np.flatnonzero(np.diff(rows) != 1) + 1
        runs = [(int(r[0]), int(r[-1]) + 1) for r in np.split(rows, breaks)]
        return {k: np.concatenate([f.get_slice(k)[a:b] for a, b in runs]) for k in f.keys()}


def read_specs(path) -> list[rooms.RoomSpec]:
    """The specs beside a shard (`path` is the shard's path), one per room."""
    return [rooms.from_json(line) for line in _specs_path(Path(path)).read_text().splitlines() if line]
