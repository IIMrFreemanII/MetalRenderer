import numpy as np
import torch

import evaluate
import model as model_lib
import rooms
import tokens


def test_grouped_predict_matches_one_at_a_time():
    torch.manual_seed(0)
    m = model_lib.RayTransformer(width=32, heads=4, enc_layers=1, dec_layers=1, freqs=4)
    enc = [tokens.encode(rooms.generate(s), v) for s in range(3) for v in range(2)]
    tk, mk = np.stack([e[0] for e in enc]), np.stack([e[1] for e in enc])
    one = evaluate.predict(m, tk, mk, 10, 16, "cpu", rays_per_call=37, group=1)
    grouped = evaluate.predict(m, tk, mk, 10, 16, "cpu", rays_per_call=100, group=4)
    assert one.shape == (6, 10, 16, 3)
    assert np.abs(one - grouped).max() < 1e-5
