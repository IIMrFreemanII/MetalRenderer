"""RayTransformer: a set of scene tokens is encoded once, rays query it by cross-attention.

Only Linear, LayerNorm, GELU, softmax attention, sin/cos and (with a refiner) 3x3 convolutions are used, so the model
can be rebuilt layer for layer in MLX.

Two sharpness options, both off by default (P6.7 in the plan):
- `geometry_bias`: each decoder layer adds a per-head bias to the ray-to-token attention, an MLP of six features of
  the ray against the token's shape and bounding spheres (`ray_token_features`). Geometry put in by hand. "exact"
  tests spheres and capped cylinders exactly; True (the first version) treats every token as its oriented box.
- `refiner` > 0: a small CNN over the decoded image adds a residual to the log radiance. Training then samples
  square patches of rays (`patch` in `forward`), inference runs it over the whole image.
"""
import math

import torch
import torch.nn as nn
import torch.nn.functional as F


# How attention is computed: "sdpa" (F.scaled_dot_product_attention) or "matmul". The same weights and the same
# result either way; a module-level switch so it never enters a checkpoint's config.
ATTENTION = "sdpa"


class Attention(nn.Module):
    def __init__(self, width: int, heads: int):
        super().__init__()
        assert width % heads == 0
        self.heads = heads
        self.q = nn.Linear(width, width)
        self.k = nn.Linear(width, width)
        self.v = nn.Linear(width, width)
        self.out = nn.Linear(width, width)

    def _split(self, x):
        b, n, w = x.shape
        return x.reshape(b, n, self.heads, w // self.heads).transpose(1, 2)

    def forward(self, x, context, key_mask, bias=None):
        """x [B,N,W] queries, context [B,T,W] keys/values, key_mask bool [B,T] (True = attend), bias None or float
        [B,heads,N,T] added to the attention logits."""
        q, k, v = self._split(self.q(x)), self._split(self.k(context)), self._split(self.v(context))
        attn_mask = key_mask[:, None, None, :]
        if bias is not None:
            attn_mask = bias.to(q.dtype).masked_fill(~attn_mask, float("-inf"))
        if ATTENTION == "sdpa":
            y = F.scaled_dot_product_attention(q, k, v, attn_mask=attn_mask)
        else:  # "matmul": two batched matmuls and a softmax over the (at most 24) keys
            s = (q @ k.transpose(-1, -2)) * (q.shape[-1] ** -0.5)
            s = s + attn_mask if attn_mask.dtype != torch.bool else s.masked_fill(~attn_mask, float("-inf"))
            y = s.softmax(dim=-1) @ v
        b, _, n, _ = y.shape
        return self.out(y.transpose(1, 2).reshape(b, n, -1))


class MLP(nn.Module):
    def __init__(self, width: int, ratio: int):
        super().__init__()
        self.fc1 = nn.Linear(width, ratio * width)
        self.fc2 = nn.Linear(ratio * width, width)

    def forward(self, x):
        return self.fc2(F.gelu(self.fc1(x), approximate="none"))


class EncoderBlock(nn.Module):
    def __init__(self, width: int, heads: int, ratio: int):
        super().__init__()
        self.ln1 = nn.LayerNorm(width)
        self.attn = Attention(width, heads)
        self.ln2 = nn.LayerNorm(width)
        self.mlp = MLP(width, ratio)

    def forward(self, x, key_mask):
        h = self.ln1(x)
        x = x + self.attn(h, h, key_mask)
        return x + self.mlp(self.ln2(x))


class DecoderBlock(nn.Module):
    def __init__(self, width: int, heads: int, ratio: int):
        super().__init__()
        self.ln1 = nn.LayerNorm(width)
        self.attn = Attention(width, heads)
        self.ln2 = nn.LayerNorm(width)
        self.mlp = MLP(width, ratio)

    def forward(self, x, scene, key_mask, bias=None):
        x = x + self.attn(self.ln1(x), scene, key_mask, bias)
        return x + self.mlp(self.ln2(x))


GEOMETRY_FEATURES = 6


BOX, SPHERE, CYLINDER = 0, 1, 2


def token_geometry(tokens):
    """Tokens [B,T,32] -> (centre [B,T,3], R [B,T,3,3] local-to-camera with columns u, v, u x v, half extents
    [B,T,3], shape [B,T] long: BOX for walls, boxes and rect lights, SPHERE for spheres and sphere lights, CYLINDER
    for cylinders, their axis local v). Sizes as in tokens.py: spheres (r,r,r), boxes half extents, cylinders
    (r, half height, r), walls (half u, half v, 0), sphere lights (r,0,0), rect lights (width, height, 0). Flat ones
    get 1 cm of thickness."""
    tokens = tokens.float()
    c, a, b, s = tokens[..., 6:9], tokens[..., 9:12], tokens[..., 12:15], tokens[..., 15:18]
    R = torch.stack([a, b, torch.cross(a, b, dim=-1)], dim=-1)
    kind = tokens[..., 0:6]
    h = torch.where(kind[..., 4:5] > 0.5, s[..., :1].expand_as(s), s)
    h = torch.where(kind[..., 5:6] > 0.5, 0.5 * s, h)
    shape = torch.full(kind.shape[:-1], BOX, dtype=torch.long, device=tokens.device)
    shape = torch.where((kind[..., 1] > 0.5) | (kind[..., 4] > 0.5), SPHERE, shape)
    shape = torch.where(kind[..., 3] > 0.5, CYLINDER, shape)
    return c, R, h.clamp_min(0.01), shape


def _signed_root(x):
    return torch.sign(x) * x.abs().sqrt()


def ray_token_features(rays, centre, R, half, shape=None):
    """Rays [B,N,3] (unit, from the camera at the origin) against tokens -> [B,N,T,6] float32:
    hit; log1p of the entry distance on a hit; the overlap (t_far - t_near), signed, over the distance (an angular
    edge distance, negative on a miss); the angular gaps to the bounding sphere (|half|) and to the inner sphere
    (min half); log1p of the along-ray distance of the centre.
    The interval is the exact one of each `shape` (oriented box, sphere of radius half[0], capped cylinder of radius
    half[0] and half height half[1] along local v); with `shape` None every token is a box (the first geometry bias,
    kept so its checkpoints still load). On a miss of a sphere or a cylinder's side, t_near > t_far by twice the
    signed root of the discriminant, so the overlap stays continuous across the silhouette."""
    with torch.autocast(rays.device.type, enabled=False):
        d = rays.float()
        o = -torch.einsum("btij,bti->btj", R, centre)                  # the camera in the token's frame
        dl = torch.einsum("btij,bni->bntj", R, d)                       # [B,N,T,3], unit
        ol = o[:, None].expand_as(dl)
        dls = torch.where(dl.abs() < 1e-6, torch.full_like(dl, 1e-6), dl)
        inv = 1.0 / dls
        t1, t2 = (-half - o)[:, None] * inv, (half - o)[:, None] * inv
        lo, hi = torch.minimum(t1, t2), torch.maximum(t1, t2)
        tn, tf = lo.amax(-1), hi.amin(-1)
        tc = torch.einsum("bnk,btk->bnt", d, centre)
        c2 = (centre * centre).sum(-1)[:, None]
        if shape is not None:
            r = half[..., 0][:, None]
            # sphere: |o + t d|^2 = r^2, d unit; centre along the ray at tc, half chord the signed root
            hw = _signed_root(r * r - (c2 - tc * tc))
            sph_n, sph_f = tc - hw, tc + hw
            # cylinder: side in local x-z, caps the v slab
            a = (dl[..., 0] ** 2 + dl[..., 2] ** 2).clamp_min(1e-8)
            b = ol[..., 0] * dl[..., 0] + ol[..., 2] * dl[..., 2]
            k = ol[..., 0] ** 2 + ol[..., 2] ** 2 - r * r
            mid, hw = -b / a, (_signed_root(b * b - a * k) / a).clamp(-1e4, 1e4)
            cyl_n, cyl_f = torch.maximum(mid - hw, lo[..., 1]), torch.minimum(mid + hw, hi[..., 1])
            sh = shape[:, None]
            tn = torch.where(sh == SPHERE, sph_n, torch.where(sh == CYLINDER, cyl_n, tn))
            tf = torch.where(sh == SPHERE, sph_f, torch.where(sh == CYLINDER, cyl_f, tf))
        hit = ((tf >= tn) & (tf > 0)).float()
        dist = torch.where(tc > 0, (c2 - tc * tc).clamp_min(0).sqrt(), c2.sqrt())
        scale = torch.maximum(tn.clamp_min(0), tc.abs()).clamp_min(0.1)
        rb, ri = half.norm(dim=-1)[:, None], half.amin(-1)[:, None]
        return torch.stack([
            hit,
            hit * torch.log1p(tn.clamp_min(0)),
            ((tf - tn) / scale).clamp(-4, 4),
            ((dist - rb) / scale).clamp(-4, 4),
            ((dist - ri) / scale).clamp(-4, 4),
            torch.log1p(tc.clamp_min(0)),
        ], dim=-1)


class GeometryBias(nn.Module):
    """Features [B,N,T,F] -> attention bias [B,heads,N,T]; zero at init, so training starts from the plain model."""

    def __init__(self, heads: int, hidden: int = 32):
        super().__init__()
        self.fc1 = nn.Linear(GEOMETRY_FEATURES, hidden)
        self.fc2 = nn.Linear(hidden, heads)
        nn.init.zeros_(self.fc2.weight)
        nn.init.zeros_(self.fc2.bias)

    def forward(self, f):
        return self.fc2(F.gelu(self.fc1(f), approximate="none")).permute(0, 3, 1, 2)


class Refiner(nn.Module):
    """[N,H,W,3] log radiance and [N,H,W,width] decoder features -> refined log radiance (a residual, zero at init)."""

    def __init__(self, width: int, channels: int):
        super().__init__()
        self.inp = nn.Linear(width, channels)
        self.conv1 = nn.Conv2d(channels + 3, channels, 3, padding=1)
        self.conv2 = nn.Conv2d(channels, channels, 3, padding=1)
        self.conv3 = nn.Conv2d(channels, 3, 3, padding=1)
        nn.init.zeros_(self.conv3.weight)
        nn.init.zeros_(self.conv3.bias)

    def forward(self, out, feat):
        x = torch.cat([out, self.inp(feat)], dim=-1).permute(0, 3, 1, 2)
        x = F.gelu(self.conv1(x), approximate="none")
        x = F.gelu(self.conv2(x), approximate="none")
        return out + self.conv3(x).permute(0, 2, 3, 1)


class RayTransformer(nn.Module):
    def __init__(self, width=256, heads=8, enc_layers=6, dec_layers=4, freqs=10, mlp_ratio=4, token_width=32,
                 geometry_bias=False, refiner=0):
        super().__init__()
        self.config = dict(width=width, heads=heads, enc_layers=enc_layers, dec_layers=dec_layers,
                           freqs=freqs, mlp_ratio=mlp_ratio, token_width=token_width)
        if geometry_bias:
            self.config["geometry_bias"] = geometry_bias
        self.exact_geometry = geometry_bias == "exact"
        if refiner:
            self.config["refiner"] = refiner
        self.freqs = freqs
        self.token_in = nn.Linear(token_width, width)
        self.token_out = nn.Linear(width, width)
        self.enc_blocks = nn.ModuleList([EncoderBlock(width, heads, mlp_ratio) for _ in range(enc_layers)])
        self.enc_ln = nn.LayerNorm(width)
        self.ray_embed = nn.Linear(3 + 6 * freqs, width)
        self.dec_blocks = nn.ModuleList([DecoderBlock(width, heads, mlp_ratio) for _ in range(dec_layers)])
        self.head_ln = nn.LayerNorm(width)
        self.head = nn.Linear(width, 3)
        nn.init.zeros_(self.head.bias)
        self.geometry = nn.ModuleList([GeometryBias(heads) for _ in range(dec_layers)]) if geometry_bias else None
        self.refiner = Refiner(width, refiner) if refiner else None

    @classmethod
    def from_config(cls, config):
        return cls(**config)

    def encode(self, tokens, mask):
        """tokens [B,T,token_width], mask float [B,T] (1 = real) -> [B,T,W]."""
        key_mask = mask > 0.5
        x = self.token_out(F.gelu(self.token_in(tokens), approximate="none"))
        for block in self.enc_blocks:
            x = block(x, key_mask)
        return self.enc_ln(x)

    def embed_rays(self, rays):
        parts = [rays]
        for k in range(self.freqs):
            a = (2.0 ** k) * math.pi * rays
            parts.append(torch.sin(a))
            parts.append(torch.cos(a))
        return self.ray_embed(torch.cat(parts, dim=-1))

    def decode_features(self, scene, mask, rays, tokens=None):
        """scene [B,T,W] (from encode), mask [B,T], rays [B,R,3] (any R) -> the last decoder features [B,R,W].
        `tokens` (the encoded ones) are needed with the geometry bias."""
        key_mask = mask > 0.5
        x = self.embed_rays(rays)
        f = None
        if self.geometry is not None:
            c, R, h, shape = token_geometry(tokens)
            f = ray_token_features(rays, c, R, h, shape if self.exact_geometry else None)
        for n, block in enumerate(self.dec_blocks):
            x = block(x, scene, key_mask, self.geometry[n](f) if f is not None else None)
        return x

    def head_out(self, x):
        return self.head(self.head_ln(x))

    def decode(self, scene, mask, rays, tokens=None):
        """[B,R,3] log1p radiance, without the refiner (it needs whole patches or images)."""
        return self.head_out(self.decode_features(scene, mask, rays, tokens))

    def forward(self, tokens, mask, rays, patch: int = 0):
        """Log1p radiance [B,R,3]. With a refiner, `patch` > 0 says the rays are R // patch^2 square patches, each
        row-major, and the refiner runs over each; with patch 0 it is skipped."""
        x = self.decode_features(self.encode(tokens, mask), mask, rays, tokens)
        out = self.head_out(x)
        if self.refiner is None or not patch:
            return out
        b, r, w = x.shape
        n = r // (patch * patch)
        out = self.refiner(out.reshape(b * n, patch, patch, 3), x.reshape(b * n, patch, patch, w))
        return out.reshape(b, r, 3)

    @staticmethod
    def to_radiance(out):
        return torch.expm1(torch.relu(out))


def parameter_count(model) -> int:
    return sum(p.numel() for p in model.parameters())
