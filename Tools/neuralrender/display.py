"""The display transform and the image metrics of phase P.

The display transform is the one the engine's `plain()` look gives (tone map none, no post): linear radiance clamped
to [0, 1], then the sRGB curve. P's numbers and the engine's mean the same because of that. PSNR and SSIM are taken on
display images in [0, 1].
"""

from __future__ import annotations

import numpy as np

LUMA = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)


def to_display(linear: np.ndarray) -> np.ndarray:
    """Linear radiance [..., 3] → display values in [0, 1] (clamp, then the sRGB curve). Non-finite values become 0."""
    x = np.nan_to_num(np.asarray(linear, dtype=np.float32), nan=0.0, posinf=1.0, neginf=0.0)
    x = np.clip(x, 0.0, 1.0)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * np.power(x, 1.0 / 2.4) - 0.055).astype(np.float32)


def to_png8(linear: np.ndarray) -> np.ndarray:
    """Linear radiance [H, W, 3] → uint8 display image."""
    return np.round(to_display(linear) * 255.0).astype(np.uint8)


def psnr(a: np.ndarray, b: np.ndarray) -> float:
    """PSNR in dB of two display images in [0, 1] (peak 1). Equal images give inf."""
    mse = float(np.mean((np.asarray(a, np.float64) - np.asarray(b, np.float64)) ** 2))
    return float("inf") if mse == 0.0 else float(10.0 * np.log10(1.0 / mse))


def _gaussian_window(size: int = 11, sigma: float = 1.5) -> np.ndarray:
    x = np.arange(size, dtype=np.float64) - (size - 1) / 2.0
    g = np.exp(-(x * x) / (2.0 * sigma * sigma))
    return g / g.sum()


def _filter(img: np.ndarray, g: np.ndarray) -> np.ndarray:
    """Separable 'valid' filtering of a 2-D image with the 1-D window g."""
    k = len(g)
    rows = sum(g[i] * img[:, i:img.shape[1] - k + 1 + i] for i in range(k))
    return sum(g[i] * rows[i:rows.shape[0] - k + 1 + i, :] for i in range(k))


def ssim(a: np.ndarray, b: np.ndarray) -> float:
    """SSIM (Wang et al. 2004: 11x11 Gaussian window, sigma 1.5, K1 0.01, K2 0.03) on the luma of two display images
    in [0, 1], [H, W, 3], averaged over the valid window positions."""
    ya = np.asarray(a, np.float64) @ LUMA.astype(np.float64)
    yb = np.asarray(b, np.float64) @ LUMA.astype(np.float64)
    size = min(11, ya.shape[0], ya.shape[1])     # a smaller window for images under 11 px (tests)
    g = _gaussian_window(size - (1 - size % 2))
    c1, c2 = 0.01 ** 2, 0.03 ** 2
    mu_a, mu_b = _filter(ya, g), _filter(yb, g)
    saa = _filter(ya * ya, g) - mu_a * mu_a
    sbb = _filter(yb * yb, g) - mu_b * mu_b
    sab = _filter(ya * yb, g) - mu_a * mu_b
    s = ((2 * mu_a * mu_b + c1) * (2 * sab + c2)) / ((mu_a * mu_a + mu_b * mu_b + c1) * (saa + sbb + c2))
    return float(s.mean())


def _window(y: np.ndarray, r: int, op) -> np.ndarray:
    """`op` (np.min or np.max) of each (2r+1)^2 window of a 2-D image, edges clamped."""
    w = np.lib.stride_tricks.sliding_window_view(np.pad(y, r, mode="edge"), (2 * r + 1, 2 * r + 1))
    return op(w, axis=(-2, -1))


def detail_masks(ref: np.ndarray, highlight: float = 0.1, edge: float = 0.04) -> tuple[np.ndarray, np.ndarray]:
    """(highlight, edge) boolean masks [H, W] of a display reference [H, W, 3]: highlights are pixels whose luma is
    `highlight` above its 15x15 opening (a white top-hat: bright details narrower than 15 px, such as specular glints,
    small visible lights and thin lit rims, while step edges stay out); edges are pixels whose luma gradient (central differences)
    exceeds `edge`, grown by one pixel (silhouettes, creases, shadow borders)."""
    y = np.asarray(ref, np.float64) @ LUMA.astype(np.float64)
    hl = (y - _window(_window(y, 7, np.min), 7, np.max)) > highlight
    gy, gx = np.gradient(y)
    e = np.hypot(gx, gy) > edge
    p = np.pad(e, 1)
    grown = np.zeros_like(e)
    for dy in range(3):
        for dx in range(3):
            grown |= p[dy:dy + e.shape[0], dx:dx + e.shape[1]]
    return hl, grown


def masked_sse(a: np.ndarray, b: np.ndarray, mask: np.ndarray) -> tuple[float, int]:
    """(sum of squared differences, value count) of two display images [H, W, 3] over a pixel mask, for PSNR pooled
    over many images: 10 log10(count / sse)."""
    d = (np.asarray(a, np.float64) - np.asarray(b, np.float64))[mask]
    return float((d * d).sum()), int(d.size)


def pooled_psnr(sse: float, count: int) -> float:
    if count == 0:
        return float("nan")
    return float("inf") if sse == 0.0 else float(10.0 * np.log10(count / sse))
