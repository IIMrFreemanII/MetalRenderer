"""Rollout fine-tuning (finetune.py) and its validation (validate.py) on the port: MLX's Adam, the corrective targets at
depth 0, a few steps end to end, and the drop / settled / rest tests on a few steps."""
import json
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

import torch  # noqa: E402

import data as data_lib  # noqa: E402
import finetune  # noqa: E402
import model as model_lib  # noqa: E402
import validate  # noqa: E402
from conftest import DATASET, need  # noqa: E402

DATA = Path("~/MetalRendererNeuralPhysics").expanduser()
WORLDS = DATA / "worlds" / "piles-1"
if not WORLDS.exists():
    WORLDS = DATA / "worlds"   # (a flat folder of worlds files)
GNN2 = DATA / "runs" / "gnn-2" / "checkpoints" / "10000.safetensors"


def _need():
    need(DATASET / "index.json", GNN2, WORLDS)


def test_mlx_adam_equals_a_hand_computation():
    w = torch.tensor([1.0, -2.0], dtype=torch.float64, requires_grad=True)
    opt = finetune.MLXAdam([w], lr=0.1, betas=(0.9, 0.999), eps=1e-8)
    grads = [np.array([0.5, -1.0]), np.array([0.25, 2.0]), np.array([-0.5, 0.1])]
    p, m, v = np.array([1.0, -2.0]), np.zeros(2), np.zeros(2)
    for g in grads:
        w.grad = torch.tensor(g, dtype=torch.float64)
        opt.step()
        m = 0.9 * m + 0.1 * g
        v = 0.999 * v + 0.001 * g * g
        p = p - 0.1 * m / (np.sqrt(v) + 1e-8)   # (no bias correction)
    np.testing.assert_allclose(w.detach().numpy(), p, rtol=1e-12, atol=1e-12)
    # (the first step is not lr x sign(g) as Adam's: it is lr x 0.1 g / (0.0316 |g|))
    w2 = torch.tensor([1.0], dtype=torch.float64, requires_grad=True)
    o2 = finetune.MLXAdam([w2], lr=0.1)
    w2.grad = torch.tensor([2.0], dtype=torch.float64)
    o2.step()
    assert abs((1.0 - w2.item()) - 0.1 * 0.2 / (np.sqrt(0.001 * 4) + 1e-8)) < 1e-9


def test_targets_at_depth_0_are_the_episodes_own():
    _need()
    ds = data_lib.Dataset(DATASET)
    model, _, normaliser = model_lib.load(GNN2)
    seeds = ds.seeds("train")[:2]
    group = finetune.Group(seeds, ds, WORLDS, "cpu", model, normaliser, "cpu")
    rows = np.array([10, 200])
    group.load(rows, np.array([False, False]))
    c = group.rollout.begin()
    targets, drift, at_rest = group.targets(c)
    g = group.rollout.graphs(c, scale=normaliser, targets=targets)
    moving = g.moving.numpy() > 0
    assert moving.sum() > 0
    bf, bc = group.batch.host["body_first"], group.batch.host["body_count"]
    for w, (e, r) in enumerate(zip(group.eps, rows)):
        sl = slice(int(bf[w]), int(bf[w] + bc[w]))
        want = e.motion[1][r]
        m = moving[sl]
        np.testing.assert_allclose(targets[sl][m], want[m], rtol=0, atol=1e-5)
        assert float(drift[sl].max()) < 1e-5   # (the port loaded at the row is the episode's pose)
    assert np.array_equal(group.rollout.rows, rows)


def test_finetune_three_steps(tmp_path, monkeypatch):
    _need()
    monkeypatch.setattr(finetune, "HORIZONS", (2, 3, 4))
    monkeypatch.setattr(finetune, "REST_STEPS", 3)
    saved = []
    run = tmp_path / "run"
    finetune.main(["--from", str(GNN2), "--data", str(DATASET), "--worlds", str(WORLDS), "--run", str(run),
                   "--steps", "3", "--graphs", "2", "--groups", "1", "--depth-start", "1", "--depth-end", "2",
                   "--rest-share", "0.5", "--rest-weight", "10", "--val-every", "0", "--checkpoint-every", "0",
                   "--val-episodes", "1", "--rest-episodes", "2", "--rebuild-every", "2", "--torch-device", "cpu",
                   "--device", "cpu"], on_checkpoint=lambda: saved.append(1))
    log = [json.loads(x) for x in (run / "log.jsonl").read_text().splitlines()]
    train_logs = [x for x in log if "loss" in x]
    assert train_logs and all(np.isfinite(x["loss"]) and np.isfinite(x["huber"]) for x in train_logs)
    print("ms/step", train_logs[-1]["msPerStep"], {k: round(v, 1) for k, v in train_logs[-1].items() if k.startswith("ms")})
    assert [x["step"] for x in log if "valDrop10" in x] == [0, 3]
    assert all(np.isfinite(x["valDrop10"]) for x in log if "valDrop10" in x)
    assert (run / "latest.txt").read_text() == "3" and saved
    assert (run / "checkpoints" / "3-optimizer.pt").exists()
    cfg = json.loads((run / "finetune.json").read_text())
    assert cfg["steps"] == 3 and cfg["groups"] == 1 and cfg["restWeight"] == 10
    model, _, normaliser = model_lib.load(run / "checkpoints" / "3.safetensors")
    source, _, _ = model_lib.load(GNN2)
    changed = any(not torch.equal(a, b) for a, b in zip(model.state_dict().values(), source.state_dict().values()))
    assert changed
    assert all(torch.isfinite(t).all() for t in model.state_dict().values())


def test_rest_test_and_drop_and_settled_on_two_seeds():
    _need()
    ds = data_lib.Dataset(DATASET)
    model, _, normaliser = model_lib.load(GNN2)
    seeds = ds.seeds("val")[:2]
    d, s60, s120 = validate.drop_and_settled(model, normaliser, ds, WORLDS, seeds, "cpu", "cpu", horizons=(3, 5, 6))
    assert all(np.isfinite([d, s60, s120]))
    assert d > 0 and s60 >= 0
    r = validate.rest_test(model, normaliser, ds, WORLDS, seeds, steps=61, device="cpu", torch_device="cpu")
    assert r["episodes"] + r["skipped"] == 2
    for key in ("meanSpeed", "firstSpeed", "lateSpeed", "fastShare", "turningShare", "drift", "maxDrift"):
        assert np.isfinite(r[key]), key
    if r["episodes"]:
        assert r["bodies"] > 0 and len(r["asleep"]) == 1 and 0 <= r["asleep"][0] <= 1
    v = validate.validate_all(model, normaliser, ds, WORLDS, seeds, seeds, "cpu", "cpu", horizons=(2, 3, 4), rest_steps=3)
    assert all(np.isfinite(x) for x in v.values())
