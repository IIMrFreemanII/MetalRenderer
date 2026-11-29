"""RayTransformer: a set of scene tokens is encoded once, rays query it by cross-attention.

Only Linear, LayerNorm, GELU, softmax attention and sin/cos are used, so the model can be rebuilt layer for layer in MLX.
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

    def forward(self, x, context, key_mask):
        """x [B,N,W] queries, context [B,T,W] keys/values, key_mask bool [B,T] (True = attend)."""
        q, k, v = self._split(self.q(x)), self._split(self.k(context)), self._split(self.v(context))
        attn_mask = key_mask[:, None, None, :]
        if ATTENTION == "sdpa":
            y = F.scaled_dot_product_attention(q, k, v, attn_mask=attn_mask)
        else:  # "matmul": two batched matmuls and a softmax over the (at most 24) keys
            s = (q @ k.transpose(-1, -2)) * (q.shape[-1] ** -0.5)
            y = s.masked_fill(~attn_mask, float("-inf")).softmax(dim=-1) @ v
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

    def forward(self, x, scene, key_mask):
        x = x + self.attn(self.ln1(x), scene, key_mask)
        return x + self.mlp(self.ln2(x))


class RayTransformer(nn.Module):
    def __init__(self, width=256, heads=8, enc_layers=6, dec_layers=4, freqs=10, mlp_ratio=4, token_width=32):
        super().__init__()
        self.config = dict(width=width, heads=heads, enc_layers=enc_layers, dec_layers=dec_layers,
                           freqs=freqs, mlp_ratio=mlp_ratio, token_width=token_width)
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

    def decode(self, scene, mask, rays):
        """scene [B,T,W] (from encode), mask [B,T], rays [B,R,3] (any R) -> [B,R,3] log1p radiance."""
        key_mask = mask > 0.5
        x = self.embed_rays(rays)
        for block in self.dec_blocks:
            x = block(x, scene, key_mask)
        return self.head(self.head_ln(x))

    def forward(self, tokens, mask, rays):
        return self.decode(self.encode(tokens, mask), mask, rays)

    @staticmethod
    def to_radiance(out):
        return torch.expm1(torch.relu(out))


def parameter_count(model) -> int:
    return sum(p.numel() for p in model.parameters())
