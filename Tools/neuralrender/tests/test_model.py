import pytest
import torch

from model import RayTransformer, parameter_count


def small():
    torch.manual_seed(0)
    return RayTransformer(width=32, heads=4, enc_layers=2, dec_layers=2, freqs=4).eval()


def make(B=2, T=10, R=7, real=6):
    torch.manual_seed(1)
    tokens = torch.randn(B, T, 32)
    mask = torch.zeros(B, T)
    mask[:, :real] = 1
    rays = torch.nn.functional.normalize(torch.randn(B, R, 3), dim=-1)
    return tokens, mask, rays


def test_shapes():
    m = small()
    tokens, mask, rays = make()
    with torch.no_grad():
        enc = m.encode(tokens, mask)
        assert enc.shape == (2, 10, 32)
        out = m(tokens, mask, rays)
        assert out.shape == (2, 7, 3)
        assert m.decode(enc, mask, rays[:, :3]).shape == (2, 3, 3)
        assert m.decode(enc, mask, rays[:, :1]).shape == (2, 1, 3)
        assert (RayTransformer.to_radiance(out) >= 0).all()
    assert RayTransformer.from_config(m.config).config == m.config


def test_token_permutation_invariance():
    m = small()
    tokens, mask, rays = make(real=6)
    perm = torch.randperm(tokens.shape[1], generator=torch.Generator().manual_seed(3))
    with torch.no_grad():
        a = m(tokens, mask, rays)
        b = m(tokens[:, perm], mask[:, perm], rays)
    assert (a - b).abs().max() < 1e-5


def test_padding_ignored():
    m = small()
    tokens, mask, rays = make(real=6)
    t2 = tokens.clone()
    t2[:, 6:] = torch.randn_like(t2[:, 6:]) * 50
    with torch.no_grad():
        a = m(tokens, mask, rays)
        b = m(t2, mask, rays)
    assert (a - b).abs().max() < 1e-5


def test_rays_independent():
    m = small()
    tokens, mask, rays = make()
    with torch.no_grad():
        full = m(tokens, mask, rays)
        one = m(tokens, mask, rays[:, 2:3])
        other = rays.clone()
        other[:, [0, 1, 3, 4, 5, 6]] = torch.randn(2, 6, 3)
        changed = m(tokens, mask, other)
    assert (full[:, 2:3] - one).abs().max() < 1e-5
    assert (full[:, 2] - changed[:, 2]).abs().max() < 1e-5


def test_parameter_count():
    n = parameter_count(RayTransformer())
    print(f"default parameter count: {n:,}")
    assert 7_000_000 <= n <= 9_000_000


def test_matmul_attention_matches_sdpa():
    import model as model_lib
    torch.manual_seed(0)
    m = small()
    tok, mask, rays = torch.randn(2, 24, 32), torch.ones(2, 24), torch.nn.functional.normalize(torch.randn(2, 50, 3), dim=-1)
    mask[:, 20:] = 0
    model_lib.ATTENTION = "sdpa"
    a = m(tok, mask, rays)
    model_lib.ATTENTION = "matmul"
    try:
        b = m(tok, mask, rays)
    finally:
        model_lib.ATTENTION = "sdpa"
    assert (a - b).abs().max() < 1e-5


def test_ray_token_features_box_ahead():
    import model as model_lib
    tok = torch.zeros(1, 2, 32)
    tok[0, :, 2] = 1                                   # boxes
    tok[0, :, 9:15] = torch.tensor([1., 0, 0, 0, 1, 0])
    tok[0, 0, 6:9] = torch.tensor([0., 0, -3])         # 1 m half extents, 3 m ahead: entry at 2 m
    tok[0, 1, 6:9] = torch.tensor([5., 0, -3])         # off to the right
    tok[0, :, 15:18] = 1.0
    rays = torch.tensor([[[0., 0, -1]]])
    f = model_lib.ray_token_features(rays, *model_lib.token_geometry(tok))
    assert f.shape == (1, 1, 2, model_lib.GEOMETRY_FEATURES)
    hit, entry, overlap = f[0, 0, :, 0], f[0, 0, :, 1], f[0, 0, :, 2]
    assert hit.tolist() == [1.0, 0.0]
    assert abs(entry[0] - torch.log1p(torch.tensor(2.0))) < 1e-5
    assert overlap[0] > 0 > overlap[1]


def _shape_tokens(kinds, centres, sizes):
    tok = torch.zeros(1, len(kinds), 32)
    for i, (k, c, s) in enumerate(zip(kinds, centres, sizes)):
        tok[0, i, k] = 1
        tok[0, i, 6:9] = torch.tensor(c, dtype=torch.float32)
        tok[0, i, 15:18] = torch.tensor(s, dtype=torch.float32)
    tok[0, :, 9:15] = torch.tensor([1., 0, 0, 0, 1, 0])
    return tok


def test_ray_token_features_exact_shapes():
    import model as model_lib
    # sphere, box, cylinder (axis camera y) and sphere light, each 3 m ahead with 1 m radius / half extents
    tok = _shape_tokens([1, 2, 3, 4], [(0., 0, -3)] * 4, [(1., 1, 1), (1., 1, 1), (1., 1, 1), (1., 0, 0)])
    c, R, h, shape = model_lib.token_geometry(tok)
    assert shape[0].tolist() == [model_lib.SPHERE, model_lib.BOX, model_lib.CYLINDER, model_lib.SPHERE]
    def feats(points, exact=True):
        d = torch.nn.functional.normalize(torch.tensor(points), dim=-1)[None]
        return model_lib.ray_token_features(d, c, R, h, shape if exact else None)[0]
    f = feats([[0., 0, -1], [0.9, 0.9, -3], [0.9, 0, -2.1]])
    hit = f[..., 0].tolist()
    assert hit[0] == [1, 1, 1, 1]                      # straight ahead: everything, entry at 2 m
    assert torch.allclose(f[0, :, 1], torch.log1p(torch.tensor(2.0)).expand(4), atol=1e-5)
    assert hit[1] == [0, 1, 1, 0]                      # past the sphere's rim, inside the box's and cylinder's
    assert hit[2] == [0, 1, 0, 0]                      # past the cylinder's side, inside the box's corner
    assert f[1, 0, 2] < 0 < f[1, 1, 2]                 # the overlap is signed by the exact silhouette
    assert feats([[0.9, 0.9, -3]], exact=False)[0, :, 0].tolist() == [1, 1, 1, 1]   # the box version
    # down the cylinder's axis: the cap at 2 m
    tok = _shape_tokens([3], [(0., -3, 0)], [(1., 1, 1)])
    c, R, h, shape = model_lib.token_geometry(tok)
    f = model_lib.ray_token_features(torch.tensor([[[0., -1, 0]]]), c, R, h, shape)[0, 0, 0]
    assert f[0] == 1 and abs(f[1] - torch.log1p(torch.tensor(2.0))) < 1e-5


@pytest.mark.parametrize("geometry", [True, "exact"])
def test_geometry_bias_invariances(geometry):
    torch.manual_seed(0)
    m = RayTransformer(width=32, heads=4, enc_layers=1, dec_layers=2, freqs=4, geometry_bias=geometry).eval()
    for g in m.geometry:                              # non-zero, so the bias matters
        torch.nn.init.normal_(g.fc2.weight)
    tokens, mask, rays = make(real=6)
    perm = torch.randperm(10, generator=torch.Generator().manual_seed(3))
    t2 = tokens.clone()
    t2[:, 6:] = torch.randn_like(t2[:, 6:]) * 50
    with torch.no_grad():
        a = m(tokens, mask, rays)
        assert (a - m(tokens[:, perm], mask[:, perm], rays)).abs().max() < 1e-4
        assert (a - m(t2, mask, rays)).abs().max() < 1e-4
    assert RayTransformer.from_config(m.config).config == m.config


def test_refiner_patch_matches_whole_image_predict():
    import evaluate
    import rays as rays_lib
    torch.manual_seed(0)
    m = RayTransformer(width=32, heads=4, enc_layers=1, dec_layers=1, freqs=4, refiner=8).eval()
    torch.nn.init.normal_(m.refiner.conv3.weight, std=0.1)
    tokens, mask, _ = make(B=2, real=6)
    h = w = 8
    d = torch.from_numpy(rays_lib.directions(w, h).reshape(1, -1, 3)).expand(2, -1, -1)
    with torch.no_grad():
        whole = RayTransformer.to_radiance(m(tokens, mask, d, patch=8)).reshape(2, h, w, 3).numpy()
        plain = RayTransformer.to_radiance(m(tokens, mask, d)).reshape(2, h, w, 3).numpy()
    pred = evaluate.predict(m, tokens.numpy(), mask.numpy(), h, w, "cpu", rays_per_call=20)
    assert abs(pred - whole).max() < 1e-5
    assert abs(whole - plain).max() > 1e-4
