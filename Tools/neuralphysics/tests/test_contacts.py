"""contacts.collect against the engine's StepContacts.find (fixtures/contacts/classic-269): load row t, run the step's
start, collect."""
import numpy as np
import pytest

warp = pytest.importorskip("warp")
warp.config.quiet = True

from conftest import DATA, FIXTURES, need  # noqa: E402
from data import read_safetensors  # noqa: E402
from physics import contacts, narrow  # noqa: E402
from physics.layout import Batch, World  # noqa: E402
from physics.step import Stepper  # noqa: E402

WORLD = DATA / "worlds" / "classic-269.safetensors"
FIXTURE = FIXTURES / "contacts" / "classic-269.safetensors"


def run_row(batch, stepper, state, flags, grab, t):
    batch.load_rows(state[t], flags[t], grab[t][None])
    stepper.begin()
    return contacts.to_numpy(contacts.collect(batch), batch)


def load():
    need(WORLD, FIXTURE)
    a, _ = read_safetensors(FIXTURE)
    return World.load(WORLD), a


def test_collect_equals_the_engines():
    world, a = load()
    batch = Batch.build([world], device="cpu")
    stepper = Stepper(batch, narrow.narrow_phase)
    state, flags, grab = a["state"], a["flags"], a["grab"]
    starts = a["contacts.pairStarts"]
    rows = len(a["contacts.flags"])
    worst = 0.0
    for t in range(0, rows, 5):
        (pb, pd, fl), = run_row(batch, stepper, state, flags, grab, t)
        lo, hi = int(starts[t]), int(starts[t + 1])
        assert np.array_equal(pb, a["contacts.pairBodies"][lo:hi]), f"row {t}: pair bodies differ"
        assert np.array_equal(fl, a["contacts.flags"][t]), f"row {t}: flags differ"
        if hi > lo:
            worst = max(worst, float(np.abs(pd - a["contacts.pairData"][lo:hi]).max()))
    print(f"worst pair-data difference: {worst:.3g}")
    assert worst < 1e-5


def test_batch_equals_singles():
    world, a = load()
    state, flags, grab = a["state"], a["flags"], a["grab"]
    rows = (3, 40)
    singles = []
    for t in rows:
        batch = Batch.build([world], device="cpu")
        singles.append(run_row(batch, Stepper(batch, narrow.narrow_phase), state, flags, grab, t)[0])
    batch = Batch.build([world, world], device="cpu")
    batch.load_rows(np.concatenate([state[t] for t in rows]), np.concatenate([flags[t] for t in rows]),
                    np.stack([grab[t] for t in rows]))
    Stepper(batch, narrow.narrow_phase).begin()
    out = contacts.to_numpy(contacts.collect(batch), batch)
    for got, want in zip(out, singles):
        for g, w in zip(got, want):
            assert np.array_equal(g, w)
