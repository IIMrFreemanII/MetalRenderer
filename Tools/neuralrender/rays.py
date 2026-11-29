"""Camera frames and pixel rays. Camera space: +x right, +y up, -z forward; world up is +y."""
from __future__ import annotations

import math

import numpy as np

WIDTH, HEIGHT, FOV_Y = 320, 200, 60.0


def camera_to_world(view) -> np.ndarray:
    """4x4 float64 with columns right = normalize(forward x (0,1,0)), up = right x forward, back = -forward, position."""
    pos = np.asarray(view.position, dtype=np.float64)
    fwd = np.asarray(view.target, dtype=np.float64) - pos
    fwd /= np.linalg.norm(fwd)
    right = np.cross(fwd, (0.0, 1.0, 0.0))
    right /= np.linalg.norm(right)
    up = np.cross(right, fwd)
    m = np.eye(4)
    m[:3, 0], m[:3, 1], m[:3, 2], m[:3, 3] = right, up, -fwd, pos
    return m


def jittered(width: int, height: int, fov_y: float, pixels_ij: np.ndarray) -> np.ndarray:
    """Unit camera-space rays [N,3] for continuous pixel coordinates (row, col); a pixel's centre is +0.5."""
    p = np.asarray(pixels_ij, dtype=np.float64)
    t = math.tan(math.radians(fov_y) / 2.0)
    x = (p[:, 1] / width * 2.0 - 1.0) * t * (width / height)
    y = (1.0 - p[:, 0] / height * 2.0) * t
    d = np.stack([x, y, -np.ones_like(x)], axis=1)
    d /= np.linalg.norm(d, axis=1, keepdims=True)
    return d.astype(np.float32)


def directions(width: int = WIDTH, height: int = HEIGHT, fov_y: float = FOV_Y) -> np.ndarray:
    """Unit camera-space rays through pixel centres, float32 [H,W,3], row 0 at the top."""
    i, j = np.meshgrid(np.arange(height) + 0.5, np.arange(width) + 0.5, indexing="ij")
    ij = np.stack([i.ravel(), j.ravel()], axis=1)
    return jittered(width, height, fov_y, ij).reshape(height, width, 3)
