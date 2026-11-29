import math

import numpy as np

import rays
import rooms
import tokens

MAT = rooms.Material((0.5, 0.25, 0.75), 0.6, 1.0)


def hand_spec():
    walls = tuple(rooms.Material((0.5, 0.5, 0.5), 0.5, 0.0) for _ in range(6))
    obj = rooms.Object("box", (1.0, 0.5, 0.0), 0.0, (0.5, 0.5, 0.5), MAT)
    sph = rooms.Object("sphere", (0.0, 0.4, -1.0), 0.0, (0.4, 0.4, 0.4), MAT)
    light = rooms.Light("rect", (0.0, 2.999, 0.0), (0.0, -1.0, 0.0), (1.0, 0.5), (3.0, 3.0, 3.0))
    views = (rooms.View((0.0, 1.0, 3.0), (0.0, 1.0, 0.0)), rooms.View((3.0, 1.0, 0.0), (0.0, 1.0, 0.0)))
    return rooms.RoomSpec(0, "usual", (5.0, 3.0, 5.0), walls, (obj, sph), (light,), views)


def test_shapes_mask_order():
    t, m = tokens.encode(hand_spec(), 0)
    assert t.shape == (24, 32) and t.dtype == np.float32 and m.shape == (24,) and m.dtype == np.float32
    assert m.tolist() == [1.0] * 9 + [0.0] * 15
    assert (t[9:] == 0).all()
    assert [int(np.argmax(t[i, :6])) for i in range(9)] == [0] * 6 + [2, 1, 5]


def test_known_object_centres():
    spec = hand_spec()
    box0 = 6  # tokens: 6 walls, then the box
    t, _ = tokens.encode(spec, 0)
    assert np.allclose(t[box0, 6:9], (1.0, -0.5, -3.0), atol=1e-6)
    assert np.allclose(t[box0 + 1, 6:9], (0.0, -0.6, -4.0), atol=1e-6)
    assert abs(t[box0, 27] - math.sqrt(1 + 0.25 + 9)) < 1e-5
    # rotation: identity camera frame, yaw 0 -> first two columns of identity
    assert np.allclose(t[box0, 9:15], (1, 0, 0, 0, 1, 0), atol=1e-6)
    # second view: camera at (3,1,0) looking -x; camera x is world -z
    t2, _ = tokens.encode(spec, 1)
    assert np.allclose(t2[box0 + 1, 6:9], (1.0, -0.6, -3.0), atol=1e-6)
    assert np.allclose(t2[box0, 6:9], (0.0, -0.5, -2.0), atol=1e-6)
    # world x axis seen from this camera is camera +z (back)... column 0 of R_w2c: (0,0,1)
    assert np.allclose(t2[box0, 9:15], (0, 0, 1, 0, 1, 0), atol=1e-6)


def test_features():
    spec = hand_spec()
    t, _ = tokens.encode(spec, 0)
    box, sph, rect = t[6], t[7], t[8]
    assert np.allclose(box[15:18], (0.5, 0.5, 0.5)) and np.allclose(box[18:21], MAT.albedo)
    assert abs(box[21] - 0.6) < 1e-6 and box[22] == 1.0 and (box[23:26] == 0).all()
    assert abs(box[26] - math.log(8 * 0.125)) < 1e-5
    assert abs(sph[26] - math.log(4 / 3 * math.pi * 0.4**3)) < 1e-5
    assert np.allclose(rect[18:23], 0) and np.allclose(rect[23:26], math.log1p(3.0), atol=1e-6)
    assert abs(rect[26] - math.log(0.5)) < 1e-5
    # ceiling rect faces -y: third column (0,-1,0) in this axis-aligned camera; first two (1,0,0),(0,0,1)
    assert np.allclose(rect[9:15], (1, 0, 0, 0, 0, 1), atol=1e-6)
    wall = t[0]
    assert np.allclose(wall[15:18], (2.5, 1.5, 0.0))  # -x wall: half Z, half H
    assert abs(wall[26] - math.log(4 * 2.5 * 1.5)) < 1e-5


def test_encode_camera_matches_encode():
    spec = rooms.generate(5)
    a, m = tokens.encode(spec, 2)
    b, m2 = tokens.encode_camera(spec, rays.camera_to_world(spec.views[2]))
    assert (a == b).all() and (m == m2).all()


def test_rotations_orthonormal_and_finite():
    for seed in range(50):
        for s in rooms.SETS:
            spec = rooms.generate(seed, s)
            t, m = tokens.encode(spec, seed % 4)
            assert np.isfinite(t).all() and m.sum() == 6 + len(spec.objects) + len(spec.lights) <= 24
            c0, c1 = t[:, 9:12], t[:, 12:15]
            real = m > 0
            assert np.allclose(np.linalg.norm(c0[real], axis=1), 1, atol=1e-5)
            assert np.allclose((c0 * c1).sum(1)[real], 0, atol=1e-5)
