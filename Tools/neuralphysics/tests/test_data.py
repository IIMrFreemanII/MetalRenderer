import numpy as np
import pytest

from conftest import DATASET, need
from data import Dataset, Sampler, fit_normaliser, step_angular, normaliser_from_metadata
from conftest import WEIGHTS


@pytest.fixture(scope="module")
def ds():
    need(DATASET / "index.json", DATASET / "episodes" / "269.safetensors", DATASET / "contacts" / "269.safetensors",
         DATASET / "constants" / "269.safetensors")
    return Dataset(DATASET)


def test_seed_269_round_trip(ds):
    ep = ds.episode(269)
    assert ep.seed == 269 and ep.state.shape == (601, 182, 13) and ep.steps == 600 and ep.bodies == 182
    assert ep.flags.shape == (601, 182) and ep.grab.shape == (601, 8) and ep.kicks.shape == (0, 8)
    ct = ds.contacts(269)
    assert ct.steps == 600 and ct.flags.shape == (600, 182)
    assert ct.pair_starts.shape == (601,) and ct.pair_starts[0] == 0
    assert ct.pair_bodies.shape == (204168, 2) and ct.pair_data.shape == (204168, 11)
    assert int(ct.pair_starts[-1]) == 204168
    assert (np.diff(ct.pair_starts) >= 0).all()
    cs = ds.constants(269)
    assert cs.shape == (182, 16)
    assert np.allclose(cs[:, 0:3].sum(1), 1)            # kind one-hot
    assert (cs[:, 12] > 0).all() and (cs[:, 13:] == 0).all()   # radius, three zeros


def test_splits(ds):
    train, val, test = ds.seeds("train"), ds.seeds("val"), ds.seeds("test")
    assert 269 in test or 269 in train or 269 in val
    assert all(s % 10 == 8 for s in val) and all(s % 10 == 9 for s in test) and all(s % 10 < 8 for s in train)
    assert set(ds.seeds(None, None)) >= set(train) | set(val) | set(test)


def test_motion_row0_and_targets(ds):
    ep = ds.episode(269)
    u, targets = ep.motion
    assert u.shape == (601, 182, 6) and targets.shape == (600, 182, 6)
    assert np.array_equal(u[0], ep.state[0, :, 7:13])
    # a body's step velocity is its displacement over a step
    assert np.allclose(u[5, :, :3], (ep.state[5, :, :3] - ep.state[4, :, :3]) * 60, atol=1e-3)
    # target(t) = u(t+1) - u(t) (no kicks in 269)
    assert np.allclose(targets[10], u[11] - u[10], atol=1e-4)
    # identity quaternions: no turn
    q = np.tile(np.array([0, 0, 0, 1], np.float32), (3, 1))
    assert np.abs(step_angular(q, q)).max() == 0


def test_sampler(ds):
    s = Sampler(ds, "train", graphs=16, seed=3)
    picks = s.next_picks()
    assert len(picks) == 16
    train = set(ds.seeds("train"))
    for seed, step, _ in picks:
        assert seed in train and 0 <= step < ds.entries[seed]["steps"]
    assert len(set(s.pool)) == len(s.pool) == min(48, len(train))
    again = Sampler(ds, "train", graphs=16, seed=3).next_picks()
    assert again == picks


def test_fit_normaliser(ds):
    n = fit_normaliser(ds, graphs=32, graphs_per_batch=16, seed=1)
    assert {k: len(v) for k, v in n.items()} == {"nodeMean": 41, "nodeStd": 41, "edgeMean": 19, "edgeStd": 19,
                                                  "targetMean": 6, "targetStd": 6}
    assert all(s > 0 for k, v in n.items() if k.endswith("Std") for s in v)
    if WEIGHTS.exists():  # the app's normaliser was fitted on 256 graphs of piles-1: same ballpark
        ref = normaliser_from_metadata(WEIGHTS)
        assert np.allclose(n["targetStd"], ref["targetStd"], rtol=0.5)
