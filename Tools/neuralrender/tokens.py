"""Scene tokens in camera space: one per wall, object and light (see the plan, "Tokens and rays")."""
from __future__ import annotations

import math

import numpy as np

import rays
import rooms

WIDTH, MAX_TOKENS = 32, 24
KINDS = ("wall", "sphere", "box", "cylinder", "sphereLight", "rectLight")
_RECT_R = np.array([[1.0, 0.0, 0.0], [0.0, 0.0, -1.0], [0.0, 1.0, 0.0]])  # columns (1,0,0), (0,0,1), (0,-1,0)


def _measure(kind: str, s) -> float:
    if kind == "wall":
        return 4.0 * s[0] * s[1]
    if kind == "rectLight":
        return s[0] * s[1]
    if kind == "sphereLight":
        return 4.0 * math.pi * s[0] ** 2
    if kind == "sphere":
        return 4.0 / 3.0 * math.pi * s[0] ** 3
    if kind == "box":
        return 8.0 * s[0] * s[1] * s[2]
    return math.pi * s[0] ** 2 * 2.0 * s[1]  # cylinder


def encode_camera(spec: rooms.RoomSpec, cam_to_world: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """(tokens float32 [24,32], mask float32 [24]) of a room seen from a camera-to-world 4x4."""
    c2w = np.asarray(cam_to_world, dtype=np.float64)
    Rc = c2w[:3, :3].T  # world -> camera rotation
    t = -Rc @ c2w[:3, 3]
    toks = np.zeros((MAX_TOKENS, WIDTH), np.float32)
    mask = np.zeros(MAX_TOKENS, np.float32)
    n = 0

    def add(kind, centre, R, size, material, radiance=None):
        nonlocal n
        row = toks[n]
        row[KINDS.index(kind)] = 1.0
        cc = Rc @ np.asarray(centre, np.float64) + t
        row[6:9] = cc
        row[9:15] = (Rc @ R)[:, :2].T.reshape(6)  # first column then second column
        row[15:18] = size
        if material is not None:
            row[18:21] = material.albedo
            row[21], row[22] = material.roughness, material.metallic
        if radiance is not None:
            row[23:26] = np.log1p(radiance)
        row[26] = math.log(_measure(kind, size))
        row[27] = np.linalg.norm(cc)
        mask[n] = 1.0
        n += 1

    for ((centre, R), (hu, hv)), mat in zip(rooms.wall_frames(spec), spec.walls):
        add("wall", centre, R, (hu, hv, 0.0), mat)
    for o in spec.objects:
        add(o.shape, o.position, rooms.object_rotation(o.yaw), o.size, o.material)
    for l in spec.lights:
        if l.kind == "sphere":
            add("sphereLight", l.position, np.eye(3), (l.size[0], 0.0, 0.0), None, l.radiance)
        else:
            add("rectLight", l.position, _RECT_R, (l.size[0], l.size[1], 0.0), None, l.radiance)
    return toks, mask


def encode(spec: rooms.RoomSpec, view_index: int) -> tuple[np.ndarray, np.ndarray]:
    """Tokens and mask of a room from one of its views."""
    return encode_camera(spec, rays.camera_to_world(spec.views[view_index]))
