"""Mitsuba references of phase P: a room spec and a view in, a linear float32 image out; shards of them.

    python render_mitsuba.py --root R --name N --set usual --shards 0:2 --spp 64 [--variant scalar_rgb] [--rooms K]
"""
from __future__ import annotations

import argparse
import time
import zlib
from pathlib import Path

import numpy as np

import rays
import rooms
import shards
import tokens

F16_MAX = 65504.0


def _mi():
    import mitsuba as mi
    return mi


def default_variant() -> str:
    """cuda_ad_rgb if it loads, else metal_ad_rgb, else scalar_rgb."""
    mi = _mi()
    for v in ("cuda_ad_rgb", "metal_ad_rgb"):
        try:
            if v in mi.variants():
                mi.set_variant(v)
                return v
        except Exception:
            pass
    mi.set_variant("scalar_rgb")
    return "scalar_rgb"


def sample_seed(room_seed: int, set: str, view_index: int) -> int:
    """A stable 32-bit seed of one sample."""
    return zlib.crc32(f"{set}:{room_seed}:{view_index}".encode()) & 0xFFFFFFFF


def _tf(m) -> "object":
    return _mi().ScalarTransform4f(np.asarray(m, dtype=np.float64).tolist())


def _frame(cols, centre, scale=(1.0, 1.0, 1.0)):
    """4x4 with columns cols[0]*scale[0], cols[1]*scale[1], cols[2]*scale[2], centre."""
    m = np.eye(4)
    for k in range(3):
        m[:3, k] = np.asarray(cols[k], np.float64) * scale[k]
    m[:3, 3] = centre
    return m


def _bsdf(mat: rooms.Material) -> dict:
    return {"type": "principled", "base_color": {"type": "rgb", "value": list(mat.albedo)},
            "roughness": float(mat.roughness), "metallic": float(mat.metallic)}


def _black() -> dict:
    return {"type": "diffuse", "reflectance": {"type": "rgb", "value": [0.0, 0.0, 0.0]}}


def _sensor(view: rooms.View, spp: int, width: int, height: int) -> dict:
    return {
        "type": "perspective", "fov": rays.FOV_Y, "fov_axis": "y",
        "to_world": _mi().ScalarTransform4f().look_at(origin=list(view.position), target=list(view.target),
                                                       up=[0, 1, 0]),
        "film": {"type": "hdrfilm", "width": width, "height": height, "rfilter": {"type": "box"},
                 "pixel_format": "rgb", "component_format": "float32"},
        "sampler": {"type": "independent", "sample_count": spp},
    }


def scene_dict(spec: rooms.RoomSpec, view_index: int, spp: int, width: int = rays.WIDTH,
               height: int = rays.HEIGHT, views=None) -> dict:
    """The Mitsuba scene of a room seen from one of its views; with `views` (view indices), one sensor per view,
    `sensor<v>`, so that a room's geometry is loaded and its BVH built once for all of them."""
    views = [view_index] if views is None else list(views)
    d: dict = {"type": "scene", "integrator": {"type": "path", "max_depth": 9, "hide_emitters": False}}
    for v in views:
        d[f"sensor{v}"] = _sensor(spec.views[v], spp, width, height)
    for i, (((centre, R), (hu, hv)), mat) in enumerate(zip(rooms.wall_frames(spec), spec.walls)):
        d[f"wall{i}"] = {"type": "rectangle", "to_world": _tf(_frame(R.T, centre, (hu, hv, 1.0))),
                         "bsdf": _bsdf(mat)}
    for i, o in enumerate(spec.objects):
        p = np.asarray(o.position, np.float64)
        if o.shape == "box":
            d[f"obj{i}"] = {"type": "cube", "bsdf": _bsdf(o.material),
                            "to_world": _tf(_frame(rooms.object_rotation(o.yaw).T, p, o.size))}
        elif o.shape == "sphere":
            d[f"obj{i}"] = {"type": "sphere", "center": list(p), "radius": float(o.size[0]),
                            "bsdf": _bsdf(o.material)}
        else:
            r, hh = float(o.size[0]), float(o.size[1])
            d[f"obj{i}"] = {"type": "cylinder", "p0": list(p - (0, hh, 0)), "p1": list(p + (0, hh, 0)),
                            "radius": r, "bsdf": _bsdf(o.material)}
            d[f"obj{i}top"] = {"type": "disk", "bsdf": _bsdf(o.material), "to_world": _tf(
                _frame([(1, 0, 0), (0, 0, -1), (0, 1, 0)], p + (0, hh, 0), (r, r, 1.0)))}
            d[f"obj{i}bottom"] = {"type": "disk", "bsdf": _bsdf(o.material), "to_world": _tf(
                _frame([(1, 0, 0), (0, 0, 1), (0, -1, 0)], p - (0, hh, 0), (r, r, 1.0)))}
    for i, l in enumerate(spec.lights):
        emitter = {"type": "area", "radiance": {"type": "rgb", "value": list(l.radiance)}}
        if l.kind == "sphere":
            d[f"light{i}"] = {"type": "sphere", "center": list(l.position), "radius": float(l.size[0]),
                              "emitter": emitter, "bsdf": _black()}
        else:
            d[f"light{i}"] = {"type": "rectangle", "emitter": emitter, "bsdf": _black(), "to_world": _tf(
                _frame([(1, 0, 0), (0, 0, 1), (0, -1, 0)], l.position, (l.size[0] / 2, l.size[1] / 2, 1.0)))}
    return d


def render(spec: rooms.RoomSpec, view_index: int, spp: int, variant: str | None = None, seed: int | None = None,
           width: int = rays.WIDTH, height: int = rays.HEIGHT) -> tuple[np.ndarray, int]:
    """(linear float32 image [H,W,3], count of non-finite pixel values set to 0)."""
    mi = _mi()
    if variant is not None:
        mi.set_variant(variant)
    if seed is None:
        seed = sample_seed(spec.seed, spec.set, view_index)
    scene = mi.load_dict(scene_dict(spec, view_index, spp, width, height))
    img = np.array(mi.render(scene, spp=spp, seed=seed), dtype=np.float32).reshape(height, width, 3)
    bad = ~np.isfinite(img)
    nonfinite = int(bad.sum())
    img[bad] = 0.0
    return img, nonfinite


def render_room(spec: rooms.RoomSpec, spp: int, width: int = rays.WIDTH,
                height: int = rays.HEIGHT) -> list[tuple[np.ndarray, int]]:
    """All of a room's views from one loaded scene: [(linear float32 image [H,W,3], non-finite count)] per view.
    Each view gets the same seed as `render` gives it, so the images are the same as rendering the views apart."""
    mi = _mi()
    n = len(spec.views)
    scene = mi.load_dict(scene_dict(spec, 0, spp, width, height, views=range(n)))
    sensors = {s.id(): s for s in scene.sensors()}
    out = []
    for v in range(n):
        img = np.array(mi.render(scene, sensor=sensors[f"sensor{v}"], spp=spp,
                                 seed=sample_seed(spec.seed, spec.set, v)), dtype=np.float32).reshape(height, width, 3)
        bad = ~np.isfinite(img)
        img[bad] = 0.0
        out.append((img, int(bad.sum())))
    return out


def build_shard(set: str, index: int, spp: int, root, name: str, max_rooms: int | None = None) -> Path:
    """Render shard `index` of `set` (skipped if present). `max_rooms` limits the rooms, for demos."""
    path = shards.shard_path(root, name, set, index)
    if path.exists():
        print(f"{path} exists, skipped")
        return path
    seeds = list(shards.rooms_of_shard(index))[:max_rooms]
    toks, masks, imgs, metas, specs = [], [], [], [], []
    clamped = nonfinite_total = 0
    t0 = time.time()
    for seed in seeds:
        spec = rooms.generate(seed, set)
        specs.append(spec)
        for v, (img, nf) in enumerate(render_room(spec, spp)):
            t, m = tokens.encode(spec, v)
            clamped += int((img > F16_MAX).sum())
            toks.append(t), masks.append(m), imgs.append(np.minimum(img, F16_MAX).astype(np.float16))
            metas.append((seed, v, spp, nf))
            nonfinite_total += nf
    n = len(toks)
    shards.write_shard(path, np.stack(toks), np.stack(masks), np.stack(imgs), np.array(metas, np.int64), specs)
    dt = time.time() - t0
    print(f"{path}: {n} samples, {dt / n:.2f} s/sample, {nonfinite_total} non-finite, {clamped} clamped")
    return path


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--set", default="usual", choices=rooms.SETS)
    ap.add_argument("--shards", default="0:1", help="first:end shard indices")
    ap.add_argument("--spp", type=int, default=64)
    ap.add_argument("--variant")
    ap.add_argument("--rooms", type=int, help="rooms per shard (demos; the shard is then partial)")
    a = ap.parse_args()
    if a.variant:
        _mi().set_variant(a.variant)
    else:
        print("variant", default_variant())
    lo, hi = (int(x) for x in a.shards.split(":"))
    for i in range(lo, hi):
        build_shard(a.set, i, a.spp, a.root, a.name, a.rooms)


if __name__ == "__main__":
    main()
