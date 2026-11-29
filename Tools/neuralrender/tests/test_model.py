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
