import numpy as np
import pytest

import rays
import render_mitsuba as rm
import rooms
import shards
import tokens

W, H, SPP = 32, 20, 16
GREY = rooms.Material((0.5, 0.5, 0.5), 0.5, 0.0)
MAT = rooms.Material((0.8, 0.2, 0.2), 0.5, 0.0)


@pytest.fixture(scope="module", autouse=True)
def variant():
    import mitsuba as mi
    mi.set_variant("scalar_rgb")


def spec_of(objects=(), lights=(), view=rooms.View((0.0, 1.5, 2.0), (0.0, 1.5, 0.0))):
    return rooms.RoomSpec(0, "usual", (5.0, 3.0, 5.0), (GREY,) * 6, tuple(objects), tuple(lights), (view,) * 4)


def render(spec):
    return rm.render(spec, 0, SPP, width=W, height=H)


def best_pixel(img):
    return np.unravel_index(np.argmax(img.sum(axis=2)), img.shape[:2])


def pixel_of(direction):
    d = rays.directions(W, H, rays.FOV_Y)
    return np.unravel_index(np.argmax(d @ (np.asarray(direction) / np.linalg.norm(direction))), (H, W))


def test_finite_shape():
    spec = rooms.generate(3, "usual")
    img, nf = rm.render(spec, 0, SPP, width=W, height=H)
    assert img.shape == (H, W, 3) and img.dtype == np.float32
    assert nf == 0 and np.isfinite(img).all() and (img >= 0).all()


def test_light_brighter_than_wall():
    light = rooms.Light("sphere", (0.0, 1.5, -1.0), (0, 0, 0), (0.2, 0.0), (50.0, 50.0, 50.0))
    sph = rooms.Object("sphere", (1.0, 0.5, -1.0), 0.0, (0.5, 0.5, 0.5), MAT)
    img, _ = render(spec_of([sph], [light]))
    lum = img.sum(axis=2)
    cy, cx = pixel_of((0.0, 0.0, -3.0))  # the light sits straight ahead, 3 m away
    assert lum[cy, cx] > 5 * np.median(lum)
    by, bx = best_pixel(img)
    assert abs(by - cy) <= 1 and abs(bx - cx) <= 1


def test_projection_agrees_with_rays():
    view = rooms.View((0.0, 1.5, 2.0), (0.5, 1.2, -1.0))
    c2w = rays.camera_to_world(view)
    cam_dir = np.array([0.35, 0.25, -1.0])
    cam_dir /= np.linalg.norm(cam_dir)
    pos = c2w[:3, 3] + 2.0 * (c2w[:3, :3] @ cam_dir)  # 2 m away along that camera-space direction
    light = rooms.Light("sphere", tuple(pos), (0, 0, 0), (0.05, 0.0), (500.0, 500.0, 500.0))
    img, _ = render(spec_of([], [light], view))
    py, px = best_pixel(img)
    ey, ex = pixel_of(cam_dir)
    assert abs(py - ey) <= 1 and abs(px - ex) <= 1, ((py, px), (ey, ex))


def test_object_changes_its_pixel():
    view = rooms.View((0.0, 1.0, 2.0), (0.0, 0.5, 0.0))
    light = rooms.Light("sphere", (0.0, 2.0, 1.0), (0, 0, 0), (0.1, 0.0), (30.0, 30.0, 30.0))
    obj = rooms.Object("box", (0.0, 0.5, 0.0), 0.3, (0.4, 0.5, 0.4), MAT)
    with_obj, _ = render(spec_of([obj], [light], view))
    without, _ = render(spec_of([], [light], view))
    c = rays.camera_to_world(view)
    cam = np.linalg.inv(c) @ np.array([0.0, 0.5, 0.0, 1.0])
    py, px = pixel_of(cam[:3])
    assert np.abs(with_obj[py, px] - without[py, px]).max() > 0.01


def test_shard_round_trip(tmp_path):
    specs = [rooms.generate(s, "usual") for s in (5, 6)]
    toks, masks, imgs, metas = [], [], [], []
    for sp in specs:
        t, m = tokens.encode(sp, 0)
        img, nf = rm.render(sp, 0, SPP, width=W, height=H)
        toks.append(t), masks.append(m), imgs.append(img.astype(np.float16)), metas.append((sp.seed, 0, SPP, nf))
    p = shards.shard_path(tmp_path, "t", "usual", 0)
    shards.write_shard(p, np.stack(toks), np.stack(masks), np.stack(imgs), np.array(metas, np.int64), specs)
    d = shards.read_shard(p)
    assert d["image"].shape == (2, H, W, 3) and d["meta"][1, 0] == 6
    assert shards.read_specs(p) == specs


def test_render_room_matches_views_apart():
    """One scene with 4 sensors gives the same images as 4 scenes of one sensor each (same seeds)."""
    spec = rooms.generate(3)
    together = rm.render_room(spec, SPP, width=W, height=H)
    assert len(together) == len(spec.views)
    for v, (img, nf) in enumerate(together):
        apart, nf_apart = rm.render(spec, v, SPP, width=W, height=H)
        assert nf == nf_apart
        assert np.abs(img - apart).max() <= 1e-5 * max(1.0, float(apart.max()))
