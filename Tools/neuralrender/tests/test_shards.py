import numpy as np

import rooms
import shards
import tokens


def test_paths_and_rooms():
    p = shards.shard_path("/data", "poc", "usual", 3)
    assert str(p) == "/data/poc/usual/shard-00003.safetensors"
    assert list(shards.rooms_of_shard(2)) == list(range(128, 192))


def test_round_trip(tmp_path):
    specs = [rooms.generate(s) for s in range(3)]
    toks, masks = zip(*[tokens.encode(s, v) for s in specs for v in range(4)])
    tk, mk = np.stack(toks), np.stack(masks)
    rng = np.random.default_rng(0)
    img = rng.random((12, 8, 10, 3)).astype(np.float16)
    meta = np.arange(48, dtype=np.int64).reshape(12, 4)
    path = shards.shard_path(tmp_path, "t", "usual", 7)
    shards.write_shard(path, tk, mk, img, meta, specs)
    assert path.exists() and not list(path.parent.glob("*.tmp"))
    assert (path.parent / "specs-00007.jsonl").exists()
    d = shards.read_shard(path)
    assert d["tokens"].dtype == np.float32 and d["mask"].dtype == np.float32
    assert d["image"].dtype == np.float16 and d["meta"].dtype == np.int64
    assert (d["tokens"] == tk).all() and (d["mask"] == mk).all()
    assert (d["image"] == img).all() and (d["meta"] == meta).all()
    assert shards.read_specs(path) == specs


def test_read_shard_rows(tmp_path):
    import numpy as np
    import rooms
    import tokens
    specs = [rooms.generate(s) for s in (0, 1, 2, 3)]
    enc = [tokens.encode(sp, v) for sp in specs for v in range(4)]
    tk, mk = np.stack([e[0] for e in enc]), np.stack([e[1] for e in enc])
    meta = np.array([[s, v, 1, 0] for s in range(4) for v in range(4)], np.int64)
    image = np.arange(16 * 2 * 3 * 3, dtype=np.float16).reshape(16, 2, 3, 3)
    path = shards.shard_path(tmp_path, "t", "usual", 0)
    shards.write_shard(path, tk, mk, image, meta, specs)
    full = shards.read_shard(path)
    rows = [1, 2, 3, 8, 13, 14]
    part = shards.read_shard(path, lambda m: rows)
    for k in full:
        assert (part[k] == full[k][rows]).all()
    assert shards.read_shard(path, lambda m: [])["image"].shape == (0, 2, 3, 3)
