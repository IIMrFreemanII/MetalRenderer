"""The explosion suite (suite.py, report.py) on the CPU: a shard of two small worlds runs end to end, a planted break is
found at its row, the truth's own break is not the network's, and the report's statistics are right."""
import json
import math
from pathlib import Path

import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

import report  # noqa: E402
import suite  # noqa: E402
from conftest import need  # noqa: E402
from physics.layout import World  # noqa: E402

WORLDS = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
# (the brief's piles-1-239 isn't among the exported worlds; piles-1-0 is a small pile with a grab)
FILES = [WORLDS / "classic-269.safetensors", WORLDS / "piles-1" / "piles-1-0.safetensors"]
SEEDS = [269, 0]
KINEMATIC_ANCHORED_DISABLED = 2 | 16 | 4


def spec(weights, steps=30, horizons=(1, 10, 30), nudges=2, out=None):
    return {"set": "usual", "shard": "usual-000", "seeds": SEEDS, "worlds": [str(f) for f in FILES], "nudges": nudges,
            "start": 0, "steps": steps, "horizons": list(horizons), "weights": str(weights), "out": str(out or "")}


def run(weights, **kw):
    hooks = {k: kw.pop(k) for k in ("plant", "plant_truth") if k in kw}
    return suite.run_shard(spec(weights, **kw), device="cpu", torch_device="cpu", **hooks)


@pytest.fixture(scope="module")
def weights(weights_path):
    need(*FILES)
    return weights_path


@pytest.fixture(scope="module")
def shard(weights):
    return run(weights)


def dynamic_bodies(file):
    """(local indices of the bodies that move, their start heights)."""
    rows = World.load(file).t["bodies"].reshape(-1, 32)
    ok = (rows[:, 29] & KINEMATIC_ANCHORED_DISABLED) == 0
    return np.nonzero(ok)[0], rows[:, 1].view(np.float32)[ok]


def test_shard_runs_end_to_end(shard):
    assert shard["set"] == "usual" and shard["device"] == "cpu" and shard["nudges"] == 2
    assert shard["horizons"] == [1, 10, 30] and "gpu" in shard and shard["weights"].endswith("pile.safetensors")
    assert [p["seed"] for p in shard["piles"]] == SEEDS
    assert [(r["pile"], r["k"]) for r in shard["rollouts"]] == [(0, 0), (0, 1), (1, 0), (1, 1)]
    for p in shard["piles"]:
        for key in ("pos", "rot", "chaos_pos", "chaos_rot"):
            assert len(p[key]) == 3 and all(v is not None and math.isfinite(v) for v in p[key]), key
        assert p["pos"][0] < 0.5, p
        assert p["port_breaks"] is False and p["port_first_row"] is None
        assert p["chaos_pos"][0] < p["pos"][2] * 10
    assert all(r["exploded_row"] is None for r in shard["rollouts"])
    t = shard["timing"]
    assert t["truth_body_steps"] == (182 + 71) * 2 * 30 and t["network_body_steps"] == (182 + 71) * 2 * 30
    assert t["build_s"] > 0 and t["truth_s"] > 0 and t["network_s"] > 0
    k = shard["kinds"]
    assert len(k["count"]) == 3 and len(k["count"][0]) == suite.KINDS and k["count"][0][0] > 0
    json.dumps(shard)   # (plain types only)


def test_planted_break_is_found_at_its_row(weights):
    """Before the step that makes row 5, one body of rollout 1 of pile 0 is given 100 m/s: that rollout explodes at row
    5 (or 6), the others don't."""
    body = int(dynamic_bodies(FILES[0])[0][3])
    r = run(weights, steps=10, horizons=(1, 10), plant=(1, body, 5))
    rows = {(x["pile"], x["k"]): x["exploded_row"] for x in r["rollouts"]}
    assert rows[(0, 1)] in (5, 6), rows
    assert rows[(0, 0)] is None and rows[(1, 0)] is None and rows[(1, 1)] is None, rows
    kinds = [x for x in r["rollouts"] if (x["pile"], x["k"]) == (0, 1)][0]["kinds_broken"]
    assert kinds != 0


def test_truth_break_is_not_the_networks(weights):
    """The truth's body breaks at row 5 (100 m/s): the pile has a port break at row 5 and the network's rollouts, which
    don't break there, don't explode. The same body of the network's rollout 0 given 100 m/s at that row too: not
    counted at row 5 (the truth's breaks there) but at row 6 (it keeps its speed; the truth's doesn't)."""
    body = int(dynamic_bodies(FILES[0])[0][3])
    r = run(weights, steps=10, horizons=(1, 10), plant_truth=(0, body, 5))
    first, second = r["piles"]
    assert first["port_breaks"] and first["port_first_row"] == 5, first
    assert not second["port_breaks"]
    assert all(x["exploded_row"] is None for x in r["rollouts"]), r["rollouts"]
    both = run(weights, steps=10, horizons=(1, 10), plant=(0, body, 5), plant_truth=(0, body, 5))
    rows = {(x["pile"], x["k"]): x["exploded_row"] for x in both["rollouts"]}
    assert rows[(0, 0)] == 6, rows
    assert rows[(0, 1)] is None and rows[(1, 0)] is None and rows[(1, 1)] is None, rows


def test_report_reads_the_shard(shard, tmp_path):
    s = spec(Path("w.safetensors"), out=tmp_path)
    suite.write_result(s, shard)
    assert (tmp_path / "usual" / "usual-000.json").exists()
    report.main([str(tmp_path)])
    text = (tmp_path / "report.md").read_text()
    data = json.loads((tmp_path / "suite.json").read_text())
    assert "## usual" in text and "Chaos floor" in text and "Throughput" in text
    assert data["sets"]["usual"]["piles"] == 2 and data["sets"]["usual"]["explosions"]["of"] == 4


def test_poisson_intervals():
    lo, hi = report.poisson_interval(0, 20)
    assert lo == 0 and hi == pytest.approx(0.1844, rel=1e-3)
    lo, hi = report.poisson_interval(3, 400)
    assert hi == pytest.approx(0.02192, rel=1e-3) and lo == pytest.approx(0.001546, rel=2e-3)


def test_rate_test():
    assert report.rates_p(3, 400, 3, 400) >= 0.05
    assert report.rates_p(0, 400, 30, 400) < 0.05
    assert report.rates_p(0, 20, 0, 20) == 1.0


def test_plan():
    ps = [(s, f"w{s}") for s in range(10)]
    out = suite.shards("usual", ps, 4, nudges=3, steps=20, weights="w", out="o")
    assert [len(x["seeds"]) for x in out] == [4, 4, 2] and out[0]["shard"] == "usual-000"
    assert out[0]["nudges"] == 3 and out[0]["steps"] == 20 and out[0]["horizons"] == [1, 10] and out[0]["weights"] == "w"
    blast = suite.shards("blasts", ps)[0]
    assert (blast["start"], blast["steps"], blast["horizons"], blast["nudges"]) == (240, 360, [1, 10, 60, 120, 360], 1)
    assert suite.piles("big", "/vol/worlds", "/x")[0] == (403000, "/vol/worlds/suite/big-403000.safetensors")
    assert len(suite.piles("mixed", "/vol/worlds", "/x")) == 2000 and len(suite.piles("blasts", "/w", "/x")) == 200
    assert suite.plan_shard_piles("big", 500, 4096) == 125
