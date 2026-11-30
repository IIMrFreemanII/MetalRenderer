"""Uploads a file or a folder to the Volume `neural-physics` in chunks, skipping files already there (the same size,
and not changed here since they were sent).

`modal volume put` of a whole 10 GB folder can stall with nothing committed; here each chunk commits on its own, so a
stopped or stalled upload resumes where it was by running it again. Run with modal's own Python (sync.sh does):

    python upload.py <local path> <remote path> [--chunk-mb 512]
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import modal


def remote_files(volume: modal.Volume, remote: str) -> dict[str, tuple[int, float]]:
    """Each file there: (size, modified time)."""
    try:
        return {e.path.lstrip("/"): (e.size, e.mtime) for e in volume.listdir(remote, recursive=True)
                if e.type == modal.volume.FileEntryType.FILE}
    except Exception:   # (the folder isn't there yet)
        return {}


def up_to_date(f: Path, there) -> bool:
    """Already there: the same size, and not changed here since it was sent."""
    return there is not None and there[0] == f.stat().st_size and there[1] >= f.stat().st_mtime


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("local")
    p.add_argument("remote")
    p.add_argument("--volume", default="neural-physics")
    p.add_argument("--chunk-mb", type=float, default=512)
    a = p.parse_args()

    volume = modal.Volume.from_name(a.volume)
    local = Path(a.local).expanduser()
    remote = "/" + a.remote.strip("/")
    files = [(local, remote)] if local.is_file() else \
        [(f, f"{remote}/{f.relative_to(local).as_posix()}") for f in sorted(local.rglob("*")) if f.is_file()]
    have = remote_files(volume, remote)
    todo = [(f, r) for f, r in files if not up_to_date(f, have.get(r.lstrip("/")))]
    total = sum(f.stat().st_size for f, _ in todo)
    print(f"{local} -> {a.volume}:{remote}: {len(files)} files, {len(files) - len(todo)} already there, "
          f"{len(todo)} to send ({total / 1e9:.2f} GB)", flush=True)

    limit = a.chunk_mb * 1e6
    sent, t0, i = 0, time.time(), 0
    while i < len(todo):
        chunk, size = [], 0
        while i < len(todo) and (not chunk or size + todo[i][0].stat().st_size <= limit):
            chunk.append(todo[i])
            size += todo[i][0].stat().st_size
            i += 1
        with volume.batch_upload(force=True) as batch:
            for f, r in chunk:
                batch.put_file(f, r)
        sent += size
        dt = time.time() - t0
        rate = sent / max(dt, 1e-6)
        print(f"  {i}/{len(todo)} files, {sent / 1e9:.2f}/{total / 1e9:.2f} GB, {rate / 1e6:.1f} MB/s, "
              f"{(total - sent) / max(rate, 1) / 60:.0f} min left", flush=True)
    print("done", flush=True)


if __name__ == "__main__":
    main()
