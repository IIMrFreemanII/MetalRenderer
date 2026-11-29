"""Shard -> PNGs: `python view.py <shard> --out DIR [--count N]` writes `<seed>-<view>.png` and `sheet.png`."""
from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
from PIL import Image

import display
import shards


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("shard")
    ap.add_argument("--out", required=True)
    ap.add_argument("--count", type=int)
    a = ap.parse_args()
    d = shards.read_shard(a.shard)
    meta, image = d["meta"], d["image"]
    n = len(image) if a.count is None else min(a.count, len(image))
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    tiles = []
    for i in range(n):
        png = display.to_png8(image[i].astype(np.float32))
        p = out / f"{int(meta[i, 0])}-{int(meta[i, 1])}.png"
        Image.fromarray(png).save(p)
        tiles.append(png)
        print(p)
    cols = 4
    h, w = tiles[0].shape[:2]
    rows = (n + cols - 1) // cols
    sheet = np.zeros((rows * h, cols * w, 3), np.uint8)
    for i, t in enumerate(tiles):
        sheet[i // cols * h:(i // cols + 1) * h, i % cols * w:(i % cols + 1) * w] = t
    Image.fromarray(sheet).save(out / "sheet.png")
    print(out / "sheet.png")


if __name__ == "__main__":
    main()
