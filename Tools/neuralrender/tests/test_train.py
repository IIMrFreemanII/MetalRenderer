import json

import numpy as np

import evaluate
import train
from test_data import make_shards


def read_log(path):
    return [json.loads(l) for l in path.read_text().splitlines()]


def test_train_resume_evaluate(tmp_path):
    make_shards(tmp_path)
    make_shards(tmp_path, ((20, 21),), set="crowded")
    make_shards(tmp_path, ((2, 3), (4, 5), (0, 1)))
    run = tmp_path / "runs" / "r"
    args = ["--root", str(tmp_path), "--data", "t", "--run", "r", "--width", "32", "--heads", "4", "--enc", "1",
            "--dec", "1", "--freqs", "4", "--steps", "60", "--batch", "4", "--rays", "64", "--val-every", "30",
            "--val-count", "4", "--checkpoint-every", "30", "--warmup", "5", "--log-every", "10", "--device", "cpu",
            "--workers", "0", "--overfit", "4"]
    train.main(args)
    log = read_log(run / "log.jsonl")
    losses = [e["loss"] for e in log if "loss" in e]
    assert losses[-1] < losses[0]
    assert (run / "step-30.pt").exists() and (run / "step-60.pt").exists() and (run / "last.pt").exists()
    assert (run / "best.pt").exists() and (run / "config.json").exists()
    assert any("val_psnr" in e for e in log)

    n_before = len(log)
    train.main(args[:args.index("--steps")] + ["--steps", "80"] + args[args.index("--steps") + 2:])
    new = read_log(run / "log.jsonl")[n_before:]
    assert new and min(e["step"] for e in new) > 60 and max(e["step"] for e in new) == 80

    evaluate.main(["--root", str(tmp_path), "--run", "r", "--data", "t", "--device", "cpu", "--grids", "2",
                   "--floor-count", "8", "--bench"])
    out = run / "eval-80"
    assert (out / "report.md").exists() and (out / "eval.json").exists()
    assert (out / "grids" / "usual-0.png").exists() and (out / "grids" / "crowded-0.png").exists()
    assert "all" in (out / "report.md").read_text()
    ev = json.loads((out / "eval.json").read_text())
    assert np.isfinite(ev["sets"]["usual"]["summary"][-1]["net_psnr"])


def test_train_geometry_bias_and_refiner(tmp_path):
    make_shards(tmp_path)
    run = tmp_path / "runs" / "g"
    train.main(["--root", str(tmp_path), "--data", "t", "--run", "g", "--width", "32", "--heads", "4", "--enc", "1",
                "--dec", "1", "--freqs", "4", "--steps", "40", "--batch", "4", "--rays", "64", "--val-every", "20",
                "--val-count", "2", "--checkpoint-every", "20", "--warmup", "5", "--log-every", "10", "--device",
                "cpu", "--workers", "0", "--overfit", "4", "--geometry-bias", "--refiner", "4", "--patch", "4"])
    log = read_log(run / "log.jsonl")
    losses = [e["loss"] for e in log if "loss" in e]
    assert losses[-1] < losses[0]
    m, step, config = evaluate.load_model(tmp_path, "g", "last", "cpu")
    assert step == 40 and m.config["geometry_bias"] == "exact" and m.config["refiner"] == 4
    assert config["args"]["patch"] == 4


def test_train_hit_features_and_detail_scores(tmp_path):
    make_shards(tmp_path)
    make_shards(tmp_path, ((2, 3), (4, 5), (0, 1)))
    train.main(["--root", str(tmp_path), "--data", "t", "--run", "h", "--width", "32", "--heads", "4", "--enc", "1",
                "--dec", "1", "--freqs", "4", "--steps", "40", "--batch", "4", "--rays", "64", "--val-every", "20",
                "--val-count", "2", "--checkpoint-every", "20", "--warmup", "5", "--log-every", "10", "--device",
                "cpu", "--workers", "0", "--overfit", "4", "--geometry-bias", "--hit-features", "--detail-frac", "0.25"])
    losses = [e["loss"] for e in read_log(tmp_path / "runs" / "h" / "log.jsonl") if "loss" in e]
    assert losses[-1] < losses[0]
    m, step, _ = evaluate.load_model(tmp_path, "h", "last", "cpu")
    assert step == 40 and m.config["hit_features"] == 2
    evaluate.main(["--root", str(tmp_path), "--run", "h", "--data", "t", "--sets", "usual",
                   "--grids", "0", "--floor-count", "4", "--device", "cpu"])
    out = json.loads((tmp_path / "runs" / "h" / "eval-40" / "eval.json").read_text())
    row = out["sets"]["usual"]["summary"][-1]
    assert row["bin"] == "all" and 0 <= row["edge_share"] <= 1 and 0 <= row["highlight_share"] <= 1
    assert "highlight PSNR" in (tmp_path / "runs" / "h" / "eval-40" / "report.md").read_text()
