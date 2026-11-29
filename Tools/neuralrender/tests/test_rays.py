import math

import numpy as np

import rays
import rooms


def test_defaults_and_shape():
    d = rays.directions()
    assert d.shape == (200, 320, 3) and d.dtype == np.float32
    assert np.allclose(np.linalg.norm(d, axis=2), 1, atol=1e-6)


def test_centre_ray():
    d = rays.directions(5, 3, 60.0)  # odd sizes: the centre pixel (1, 2) looks straight ahead
    assert np.allclose(d[1, 2], (0, 0, -1), atol=1e-7)
    even = rays.directions(320, 200)
    assert np.allclose(even[99:101, 159:161].mean(axis=(0, 1)), (0, 0, -1), atol=1e-4)


def test_corner_angles():
    w, h, fov = 320, 200, 60.0
    d = rays.directions(w, h, fov)
    t = math.tan(math.radians(fov) / 2)
    # the top row's centre is half a pixel inside the top edge
    top = d[0, w // 2]
    assert abs(top[1] / -top[2] - t * (1 - 1 / h)) < 1e-4
    c = d[0, 0]  # top-left: up and left
    assert c[0] < 0 < c[1]
    assert abs(c[1] / -c[2] - t * (1 - 1 / h)) < 1e-4
    assert abs(c[0] / -c[2] + t * (w / h) * (1 - 1 / w)) < 1e-4
    br = d[-1, -1]
    assert br[0] > 0 > br[1]
    # exact edges via jittered coordinates
    e = rays.jittered(w, h, fov, np.array([[0.0, 0.0], [h, w]]))
    assert abs(math.degrees(math.atan(e[0, 1] / -e[0, 2])) - 30.0) < 1e-4
    assert abs(math.degrees(math.atan(e[1, 1] / -e[1, 2])) + 30.0) < 1e-4
    assert abs(e[1, 0] / -e[1, 2] - t * w / h) < 1e-5


def test_jittered_matches_directions():
    d = rays.directions(16, 10, 60.0)
    ij = np.array([[i + 0.5, j + 0.5] for i in range(10) for j in range(16)])
    assert np.allclose(rays.jittered(16, 10, 60.0, ij).reshape(10, 16, 3), d, atol=1e-7)


def test_camera_to_world():
    m = rays.camera_to_world(rooms.View((0.0, 1.0, 3.0), (0.0, 1.0, 0.0)))
    assert np.allclose(m, [[1, 0, 0, 0], [0, 1, 0, 1], [0, 0, 1, 3], [0, 0, 0, 1]])
    spec = rooms.generate(11)
    for v in spec.views:
        m = rays.camera_to_world(v)
        R = m[:3, :3]
        assert np.allclose(R.T @ R, np.eye(3), atol=1e-9) and np.linalg.det(R) > 0
        fwd = -R[:, 2]
        assert np.allclose(fwd, np.subtract(v.target, v.position) / math.dist(v.target, v.position))
