import math

import numpy as np

import display


def test_display_curve_known_values():
    x = np.array([[0.0, 0.0031308, 0.5, 1.0, 4.0, np.nan]], dtype=np.float32).reshape(2, 1, 3)
    d = display.to_display(x).reshape(-1)
    assert d[0] == 0.0
    assert abs(d[1] - 0.0031308 * 12.92) < 1e-6
    assert abs(d[2] - (1.055 * 0.5 ** (1 / 2.4) - 0.055)) < 1e-6
    assert abs(d[3] - 1.0) < 1e-6
    assert abs(d[4] - 1.0) < 1e-6   # clamped
    assert d[5] == 0.0              # NaN


def test_psnr_hand_computed():
    a = np.zeros((4, 4, 3), np.float32)
    b = np.full((4, 4, 3), 0.1, np.float32)
    assert abs(display.psnr(a, b) - 20.0) < 1e-5          # mse 0.01 (0.1 in float32)
    assert display.psnr(a, a) == math.inf


def test_ssim_identity_and_drop():
    rng = np.random.default_rng(0)
    a = rng.random((40, 50, 3)).astype(np.float32)
    assert abs(display.ssim(a, a) - 1.0) < 1e-9
    noisy = np.clip(a + rng.normal(0, 0.2, a.shape), 0, 1).astype(np.float32)
    assert display.ssim(a, noisy) < 0.9
