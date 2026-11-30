import math

import numpy as np
import torch

import display
import geometry
from model import RayTransformer

RAY_LIGHTS = 11 + 48          # where the per-ray light summary starts: sum of the six, then their max


def _tok(kind, centre, u, v, size):
    t = torch.zeros(32)
    t[kind] = 1
    t[6:9] = torch.tensor(centre, dtype=torch.float32)
    t[9:12] = torch.tensor(u, dtype=torch.float32)
    t[12:15] = torch.tensor(v, dtype=torch.float32)
    t[15:18] = torch.tensor(size, dtype=torch.float32)
    return t


def _feats(toks, valid, points):
    tokens = torch.stack(toks)[None]
    d = torch.nn.functional.normalize(torch.tensor(points, dtype=torch.float32), dim=-1)[None]
    return geometry.hit_features(d, tokens, torch.tensor(valid)[None])


def test_first_hit_normal_and_light_visibility():
    wall = _tok(0, (0., 0, -5), (1., 0, 0), (0., 1, 0), (3., 3, 0))         # facing the camera, 5 m ahead
    light = _tok(4, (2., 0, -3), (1., 0, 0), (0., 1, 0), (0.1, 0, 0))
    blocker = _tok(1, (1., 0, -4), (1., 0, 0), (0., 1, 0), (0.3, 0.3, 0.3))  # on the segment from the hit to the light
    toks = [wall, light, blocker]
    ray, tok = _feats(toks, [True, True, False], [[0., 0, -1]])
    ray, tok = ray[0, 0], tok[0, 0]
    assert ray[0] == 1 and abs(ray[1] - math.log1p(4.99)) < 1e-4            # the wall's near face at 4.99 m
    assert torch.allclose(ray[5:8], torch.tensor([0., 0, 1]), atol=1e-5)     # normal toward the camera
    assert torch.allclose(ray[8:11], torch.tensor([0., 0, 1]), atol=1e-5)    # straight back
    assert tok[:, 0].tolist() == [1, 0, 0]                                   # first-hit flag on the wall
    ndl, rdl, visible = tok[1, 1], tok[1, 2], tok[1, 3]
    assert abs(ndl - 1.99 / math.hypot(2, 1.99)) < 1e-3 and abs(rdl - ndl) < 1e-5 and visible == 1
    assert torch.all(tok[0, 1:] == 0) and torch.all(tok[2, 1:] == 0)        # light features only at the light
    assert abs(ray[RAY_LIGHTS + 2] - 1) < 1e-6                              # the sum: one light, visible
    _, tok = _feats(toks, [True, True, True], [[0., 0, -1]])
    assert tok[0, 0, 1, 3] == 0 and tok[0, 0, 1, 4] > 0                     # blocked; the blocker overlaps


def test_sphere_hit_and_back_light():
    ball = _tok(1, (0., 0, -3), (1., 0, 0), (0., 1, 0), (1., 1, 1))
    behind = _tok(4, (0., 0, -6), (1., 0, 0), (0., 1, 0), (0.1, 0, 0))     # behind the ball: the hit faces away
    wall = _tok(0, (0., 0, -8), (1., 0, 0), (0., 1, 0), (5., 5, 0))
    ray, tok = _feats([ball, behind, wall], [True, True, True], [[0., 0, -1]])
    assert abs(ray[0, 0, 1] - math.log1p(2.0)) < 1e-4
    assert tok[0, 0, 0, 0] == 1 and tok[0, 0, 1, 1] < -0.99 and tok[0, 0, 1, 3] == 0   # n.l -1, self-shadowed


def test_rect_light_under_the_ceiling_is_visible():
    ceiling = _tok(0, (0., 2, -3), (1., 0, 0), (0., 0, 1), (3., 3, 0))
    floor = _tok(0, (0., -1, -3), (1., 0, 0), (0., 0, -1), (3., 3, 0))
    rect = _tok(5, (0., 1.999, -3), (1., 0, 0), (0., 0, 1), (0.5, 0.5, 0))  # as tokens.py: faces down, 1 mm below
    _, tok = _feats([ceiling, floor, rect], [True, True, True], [[0., -1, -3]])
    assert tok[0, 0, 1, 0] == 1 and tok[0, 0, 2, 3] == 1                    # floor hit, the light visible


def test_hit_features_model_is_order_free():
    torch.manual_seed(0)
    m = RayTransformer(width=32, heads=4, enc_layers=1, dec_layers=2, freqs=4, geometry_bias="exact",
                       hit_features=True).eval()
    for g in m.geometry:
        torch.nn.init.normal_(g.fc2.weight)
    torch.nn.init.normal_(m.hit_in.weight, std=0.1)
    toks = [_tok(0, (0., 0, -5), (1., 0, 0), (0., 1, 0), (3., 3, 0)), _tok(4, (2., 0, -3), (1., 0, 0), (0., 1, 0),
            (0.1, 0, 0)), _tok(4, (-2., 1, -3), (1., 0, 0), (0., 1, 0), (0.2, 0, 0)),
            _tok(1, (1., 0, -4), (1., 0, 0), (0., 1, 0), (0.3, 0.3, 0.3)), _tok(2, (-1., -1, -4), (1., 0, 0),
            (0., 1, 0), (0.4, 0.4, 0.4))]
    tokens = torch.stack(toks)[None]
    tokens[0, :, 18:] = torch.rand(5, 14)
    mask = torch.ones(1, 5)
    rays = torch.nn.functional.normalize(torch.randn(1, 64, 3) * torch.tensor([0.5, 0.4, 0.0]) +
                                         torch.tensor([0., 0, -1]), dim=-1)
    perm = torch.tensor([3, 1, 4, 0, 2])
    with torch.no_grad():
        a = m(tokens, mask, rays)
        assert (a - m(tokens[:, perm], mask, rays)).abs().max() < 1e-4
    assert RayTransformer.from_config(m.config).config == m.config


def test_detail_masks():
    img = np.full((40, 40, 3), 0.3, np.float32)
    img[:, 20:] = 0.7                    # an edge at x = 20
    img[10, 5] = 1.0                     # a highlight
    hl, edge = display.detail_masks(img)
    assert hl[10, 5] and hl.sum() == 1
    assert edge[:, 19:21].all() and np.where(edge[0])[0].tolist() == [18, 19, 20, 21]   # row 0: just the step
    sse, n = display.masked_sse(img, img * 0.0 + img, edge)
    assert sse == 0 and n == edge.sum() * 3
    assert display.pooled_psnr(1.0, 100) == 20.0
