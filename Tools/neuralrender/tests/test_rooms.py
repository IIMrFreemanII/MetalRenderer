import math
import time

import numpy as np
import pytest

import rays
import rooms

SEEDS = range(1000)


def test_deterministic():
    for s in ("usual", "crowded", "lights"):
        assert rooms.generate(7, s) == rooms.generate(7, s)
    assert rooms.generate(7) != rooms.generate(8)
    assert rooms.generate(7, "usual") != rooms.generate(7, "lights")


def test_splits():
    assert rooms.split(0) == "val" and rooms.split(40) == "val"
    assert rooms.split(1) == "test" and rooms.split(21) == "test"
    assert all(rooms.split(s) == "train" for s in range(2, 20))
    kinds = [rooms.split(s) for s in range(2000)]
    assert kinds.count("val") == 100 and kinds.count("test") == 100


def test_json_round_trip():
    for s in ("usual", "crowded", "lights"):
        spec = rooms.generate(3, s)
        text = rooms.to_json(spec)
        assert "\n" not in text
        back = rooms.from_json(text)
        assert back == spec
        assert isinstance(back.size, tuple) and isinstance(back.walls, tuple)
        assert isinstance(back.objects[0].position, tuple) and isinstance(back.views[0].target, tuple)


def test_blackbody_luminance_one():
    for k in (1700, 2700, 4000, 6500, 20000):
        r, g, b = rooms.blackbody_srgb(k)
        assert min(r, g, b) >= 0
        assert abs(0.2126 * r + 0.7152 * g + 0.0722 * b - 1) < 1e-9
    assert rooms.blackbody_srgb(2700)[0] > rooms.blackbody_srgb(2700)[2]  # warm
    assert rooms.blackbody_srgb(6500)[2] > rooms.blackbody_srgb(2700)[2]


def _check(spec, set):
    X, H, Z = spec.size
    assert 3 <= X <= 6 and 3 <= Z <= 6 and 2.5 <= H <= 3.5
    assert len(spec.walls) == 6 and len(spec.views) == 4
    for w in spec.walls:
        assert all(0.1 <= a <= 0.9 for a in w.albedo) and 0.4 <= w.roughness <= 1 and w.metallic == 0
    omin, omax = {"usual": (1, 8), "crowded": (9, 14), "lights": (1, 8)}[set]
    nl = {"usual": (1, 2), "crowded": (1, 2), "lights": (3, 3)}[set]
    assert 1 <= len(spec.objects) <= omax
    assert nl[0] <= len(spec.lights) <= nl[1]
    for o in spec.objects:
        assert all(0.15 <= s <= {"crowded": 0.5}.get(set, 0.8) for s in o.size)
        assert abs(o.position[1] - (o.size[1] if o.shape != "sphere" else o.size[0])) < 1e-12
        rad = rooms.bounding_circle(o)
        assert abs(o.position[0]) + rad + 0.1 <= X / 2 + 1e-9 and abs(o.position[2]) + rad + 0.1 <= Z / 2 + 1e-9
        assert all(0.05 <= a <= 0.95 for a in o.material.albedo)
        assert 0.05 <= o.material.roughness <= 1 and o.material.metallic in (0.0, 1.0)
    for i, a in enumerate(spec.objects):
        for b in spec.objects[:i]:
            d = math.hypot(a.position[0] - b.position[0], a.position[2] - b.position[2])
            assert d >= rooms.bounding_circle(a) + rooms.bounding_circle(b) - 1e-9
    spheres = [(o.position, rooms.bounding_sphere(o)) for o in spec.objects]
    for l in spec.lights:
        if l.kind == "rect":
            assert 0.3 <= l.size[0] <= 1.2 and 0.3 <= l.size[1] <= 1.2
            assert abs(l.position[1] - (H - 0.001)) < 1e-12 and l.direction == (0.0, -1.0, 0.0)
            assert abs(l.position[0]) + l.size[0] / 2 <= X / 2 and abs(l.position[2]) + l.size[1] / 2 <= Z / 2
        else:
            r = l.size[0]
            assert 0.05 <= r <= 0.2 and 1.2 <= l.position[1] <= H - 0.3
            for c, br in spheres:
                assert math.dist(c, l.position) >= br + r + 0.2 - 1e-9
    lspheres = [(l.position, l.size[0]) for l in spec.lights if l.kind == "sphere"]
    power = sum(rooms.light_power(l) for l in spec.lights)
    assert 15 - 1e-6 <= power <= 150 + 1e-6
    for v in spec.views:
        p, t = np.array(v.position), np.array(v.target)
        assert 0.3 - 1e-9 <= p[0] + X / 2 and p[0] <= X / 2 - 0.3 + 1e-9
        assert abs(p[2]) <= Z / 2 - 0.3 + 1e-9 and 0.6 <= p[1] <= 2.0
        assert np.linalg.norm(t - p) >= 1.0 - 1e-9
        f = (t - p) / np.linalg.norm(t - p)
        assert abs(f[1]) <= 0.9 + 1e-9
        for c, br in spheres + lspheres:
            assert math.dist(c, v.position) >= br + 0.2 - 1e-9
        assert np.isfinite(rays.camera_to_world(v)).all()


@pytest.mark.parametrize("set", rooms.SETS)
def test_ranges_1000_seeds(set):
    counts = []
    for s in SEEDS:
        spec = rooms.generate(s, set)
        _check(spec, set)
        counts.append(len(spec.objects))
    print(f"{set} object counts: min {min(counts)}, mean {sum(counts) / len(counts):.2f}")
    if set == "crowded":
        assert min(counts) >= 9
    else:
        assert max(counts) <= 8 and sum(counts) / len(counts) > 4.0   # asked for 1-8: few are skipped


def test_speed():
    t = time.perf_counter()
    for s in SEEDS:
        rooms.generate(s)
    per = (time.perf_counter() - t) / 1000
    print(f"{per * 1000:.2f} ms a room")
    assert per < 0.02
