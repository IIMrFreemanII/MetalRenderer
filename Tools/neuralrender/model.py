"""RayTransformer: a set of scene tokens is encoded once, rays query it by cross-attention.

Only Linear, LayerNorm, GELU, softmax attention, sin/cos and (with a refiner) 3x3 convolutions are used, so the model
can be rebuilt layer for layer in MLX.

Sharpness options, all off by default (P6.7 in the plan):
- `geometry_bias`: each decoder layer adds a per-head bias to the ray-to-token attention, an MLP of six features of
  the ray against the token's shape and bounding spheres (`ray_token_features`). Geometry put in by hand. "exact"
  tests spheres and capped cylinders exactly; True (the first version) treats every token as its oriented box.
- `hit_features` (with the exact bias): what a one-bounce tracer knows, from the tokens (`geometry.hit_features`):
  each ray's first hit, normal and mirror direction go into the ray's query, and each light's n.l, r.l and shadow-ray
  visibility from the hit point go into the bias at that light's token. Version 2 also traces the mirror ray: what
  it hits, per token, into the bias, and what it hits first into the query.
- `refiner` > 0: a small CNN over the decoded image adds a residual to the log radiance. Training then samples
  square patches of rays (`patch` in `forward`), inference runs it over the whole image.
"""
import math

import torch
import torch.nn as nn
import torch.nn.functional as F

from geometry import (BOX, CYLINDER, GEOMETRY_FEATURES, HIT_RAY_FEATURES, HIT_TOKEN_FEATURES, SPHERE,  # noqa: F401
                      hit_features, ray_token_features, token_geometry)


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


class GeometryBias(nn.Module):
    """Features [B,N,T,F] -> attention bias [B,heads,N,T]; zero at init, so training starts from the plain model."""

    def __init__(self, heads: int, hidden: int = 32, features: int = GEOMETRY_FEATURES):
        super().__init__()
        self.fc1 = nn.Linear(features, hidden)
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
                 geometry_bias=False, refiner=0, hit_features=False):
        super().__init__()
        self.config = dict(width=width, heads=heads, enc_layers=enc_layers, dec_layers=dec_layers,
                           freqs=freqs, mlp_ratio=mlp_ratio, token_width=token_width)
        if geometry_bias:
            self.config["geometry_bias"] = geometry_bias
        self.exact_geometry = geometry_bias == "exact"
        self.hit_version = int(hit_features)          # True (the first checkpoints) is version 1
        if hit_features:
            assert self.exact_geometry, "hit features need the exact geometry bias"
            self.config["hit_features"] = hit_features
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
        bias_features = GEOMETRY_FEATURES + (HIT_TOKEN_FEATURES[self.hit_version] if hit_features else 0)
        self.geometry = nn.ModuleList([GeometryBias(heads, features=bias_features) for _ in range(dec_layers)]) \
            if geometry_bias else None
        self.hit_in = nn.Linear(HIT_RAY_FEATURES[self.hit_version], width) if hit_features else None
        if hit_features:                              # zero at init: training starts from the geometry-bias model
            nn.init.zeros_(self.hit_in.weight)
            nn.init.zeros_(self.hit_in.bias)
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
        if self.hit_in is not None:
            per_ray, per_token = hit_features(rays, tokens, key_mask, self.hit_version)
            x = x + self.hit_in(per_ray.to(x.dtype))
            f = torch.cat([f, per_token], -1)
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
