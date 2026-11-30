import numpy as np
import torch

import data
import rays
import rooms
import shards
import tokens

H, W = 10, 16


def make_shards(root, seeds_per_shard=((2, 3), (4, 5)), name="t", set="usual"):
    rng = np.random.default_rng(0)
    for index, seeds in enumerate(seeds_per_shard):
        specs = [rooms.generate(s, set) for s in seeds]
        enc = [tokens.encode(s, v) for s in specs for v in range(4)]
        tk, mk = np.stack([e[0] for e in enc]), np.stack([e[1] for e in enc])
        meta = np.array([[s, v, 1, 0] for s in seeds for v in range(4)], np.int64)
        image = (rng.random((len(tk), H, W, 3)) * 2).astype(np.float16)
        shards.write_shard(shards.shard_path(root / "data", name, set, index), tk, mk, image, meta, specs)


def test_load_and_counts(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    assert len(s) == 16 and (s.height, s.width) == (H, W)
    assert s.tokens.shape == (16, 24, 32) and s.objects.shape == (16,)
    assert s.objects[0] == len(rooms.generate(2).objects)
    assert len(data.Samples.load(tmp_path, "t", "usual", max_shards=1)) == 8
    assert len(s.first(5)) == 5


def test_split_selection(tmp_path):
    make_shards(tmp_path, ((0, 1, 2, 3), (20, 21, 22, 23)))
    s = data.Samples.load(tmp_path, "t", "usual")
    for name in ("train", "val", "test"):
        sel = s.select(name)
        assert len(sel) > 0
        assert all(rooms.split(int(x)) == name for x in sel.meta[:, 0])
    assert len(s.select("val")) == 8 and len(s.select("test")) == 8
    assert len(data.Samples.load(tmp_path, "t", "usual", split="train")) == 16
    make_shards(tmp_path, ((0, 1),), set="crowded")
    c = data.Samples.load(tmp_path, "t", "crowded")
    assert len(c.select("train")) == len(c) == 8


def test_no_jitter_rays_and_targets(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    b = data.sample_batch(s, np.random.default_rng(1), 4, 32, jitter=False)
    assert b["rays"].shape == (4, 32, 3) and b["target"].dtype == np.float32 and b["tokens"].shape == (4, 24, 32)
    d = rays.directions(W, H)
    # the batch's samples are found by matching the target pixel; each batch row came from one sample
    for k in range(4):
        i, j = b["pixels"][k, :, 0], b["pixels"][k, :, 1]
        assert np.allclose(b["rays"][k], d[i, j], atol=1e-6)
        match = [n for n in range(len(s)) if np.array_equal(s.image[n][i, j].astype(np.float32), b["target"][k])]
        assert match


def test_jitter_stays_in_pixel(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    b = data.sample_batch(s, np.random.default_rng(2), 2, 64, jitter=True)
    d = rays.directions(W, H)
    i, j = b["pixels"][..., 0], b["pixels"][..., 1]
    assert not np.allclose(b["rays"], d[i, j], atol=1e-7)
    assert np.allclose(b["rays"], d[i, j], atol=0.2)


def test_shuffle_keeps_token_with_mask(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    b = data.sample_batch(s, np.random.default_rng(3), 6, 4, jitter=False)
    originals = {tuple(np.round(r, 5)): m for n in range(len(s)) for r, m in zip(s.tokens[n], s.mask[n])}
    moved = False
    for k in range(6):
        for row, m in zip(b["tokens"][k], b["mask"][k]):
            assert originals[tuple(np.round(row, 5))] == m
        n = [n for n in range(len(s)) if sorted(map(tuple, s.tokens[n].tolist())) ==
             sorted(map(tuple, b["tokens"][k].tolist()))]
        assert n and b["mask"][k].sum() == s.mask[n[0]].sum()
        moved |= not np.array_equal(b["tokens"][k], s.tokens[n[0]])
    assert moved
    plain = data.sample_batch(s, np.random.default_rng(3), 6, 4, shuffle_tokens=False)
    assert plain["mask"].shape == (6, 24)


def test_stream_yields_tensors(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    it = iter(data.BatchStream(s, 2, 8, seed=0))
    b = next(it)
    assert b["rays"].shape == (2, 8, 3) and "pixels" not in b


def test_device_rays_match_numpy():
    rng = np.random.default_rng(1)
    ij = rng.random((50, 2)) * [H, W]
    want = rays.jittered(W, H, rays.FOV_Y, ij)
    got = data.device_rays(torch.tensor(ij[:, 0]), torch.tensor(ij[:, 1]), H, W).numpy()
    assert np.abs(got - want).max() < 1e-6


def test_device_batch_lines_up(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    ds = data.DeviceSamples(s, "cpu")
    gen = torch.Generator().manual_seed(0)
    b = data.sample_batch_device(ds, gen, 4, 32, jitter=False, shuffle_tokens=False)
    assert b["tokens"].shape == (4, 24, 32) and b["rays"].shape == (4, 32, 3) and b["target"].dtype == torch.float32
    d = rays.directions(W, H)
    pix = b["pixels"].numpy()
    for k in range(4):
        # the sample is the one whose tokens came back; its pixels and rays line up
        n = int(np.flatnonzero((s.tokens == b["tokens"][k].numpy()).all(axis=(1, 2)))[0])
        assert np.allclose(b["target"][k].numpy(), s.image[n][pix[k, :, 0], pix[k, :, 1]].astype(np.float32))
        assert np.abs(b["rays"][k].numpy() - d[pix[k, :, 0], pix[k, :, 1]]).max() < 1e-6


def test_device_shuffle_keeps_token_mask_pairs(tmp_path):
    make_shards(tmp_path)
    s = data.Samples.load(tmp_path, "t", "usual")
    ds = data.DeviceSamples(s, "cpu")
    b0 = data.sample_batch_device(ds, torch.Generator().manual_seed(3), 2, 4, shuffle_tokens=False)
    b1 = data.sample_batch_device(ds, torch.Generator().manual_seed(3), 2, 4, shuffle_tokens=True)
    for k in range(2):
        rows0 = {tuple(r) + (m,) for r, m in zip(b0["tokens"][k].tolist(), b0["mask"][k].tolist())}
        rows1 = {tuple(r) + (m,) for r, m in zip(b1["tokens"][k].tolist(), b1["mask"][k].tolist())}
        assert rows0 == rows1


def test_device_patches_are_squares(tmp_path):
    make_shards(tmp_path)
    ds = data.DeviceSamples(data.Samples.load(tmp_path, "t", "usual"), "cpu")
    gen = torch.Generator().manual_seed(0)
    b = data.sample_batch_device(ds, gen, 3, 40, jitter=False, patch=4)   # 40 rays hold 2 patches of 16
    assert b["rays"].shape == (3, 32, 3)
    pix = b["pixels"].reshape(3, 2, 4, 4, 2)
    k = torch.arange(4)
    assert (pix[..., 0] == pix[:, :, :1, :1, 0] + k[:, None]).all()
    assert (pix[..., 1] == pix[:, :, :1, :1, 1] + k[None, :]).all()
    assert (pix[..., 0] < H).all() and (pix[..., 1] < W).all()
    i, j = b["pixels"][..., 0], b["pixels"][..., 1]
    expect = data.device_rays(i + 0.5, j + 0.5, H, W)
    assert (b["rays"] - expect).abs().max() < 1e-6


def test_device_detail_sampling_is_unbiased(tmp_path):
    make_shards(tmp_path)
    ds = data.DeviceSamples(data.Samples.load(tmp_path, "t", "usual"), "cpu", detail=True)
    assert ds.detail.shape == (ds.n, H * W) and ds.detail.any()
    gen = torch.Generator().manual_seed(0)
    b = data.sample_batch_device(ds, gen, 64, 512, jitter=False, shuffle_tokens=False, detail_frac=0.5)
    flat = b["pixels"][..., 0] * W + b["pixels"][..., 1]
    tokens = b["tokens"]
    index = torch.tensor([int(np.flatnonzero((ds.tokens.numpy() == t.numpy()).all(axis=(1, 2)))[0]) for t in tokens])
    is_detail = torch.gather(ds.detail[index], 1, flat)
    share = ds.detail[index].float().mean(1)
    assert abs(is_detail.float().mean() - (0.5 + 0.5 * share.mean())) < 0.03      # half drawn from the details
    assert abs(b["weight"].mean() - 1.0) < 0.05
    # the weighted mean target matches each image's plain mean
    est = (b["weight"][..., None] * b["target"]).mean(1)
    truth = ds.image[index].float().reshape(64, -1, 3).mean(1)
    assert (est - truth).abs().mean() < 0.05
