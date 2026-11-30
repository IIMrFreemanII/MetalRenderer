"""Paths and fixtures for the port's tests. Files live outside the repo (~/MetalRendererNeuralPhysics, written by the
trainer's `export-fixtures`); a test whose files are missing skips."""
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

REPO = HERE.parents[2]
DATA = Path.home() / "MetalRendererNeuralPhysics"
FIXTURES = DATA / "fixtures"
DATASET = DATA / "datasets" / "piles-1"
WEIGHTS = REPO / "Assets" / "NeuralPhysics" / "pile.safetensors"
ROWS = [0, 30, 60, 120, 240, 480]


def need(*paths):
    for p in paths:
        if not Path(p).exists():
            pytest.skip(f"missing {p}")


@pytest.fixture(scope="session")
def weights_path():
    need(WEIGHTS)
    return WEIGHTS


@pytest.fixture(scope="session")
def graphs_file():
    """(arrays, metadata) of fixtures/graphs.safetensors."""
    need(FIXTURES / "graphs.safetensors")
    from data import read_safetensors
    return read_safetensors(FIXTURES / "graphs.safetensors")


@pytest.fixture(scope="session")
def classic269():
    """(Episode, Contacts, constants) of classic seed 269 from the fixtures' contacts file and the dataset's constants."""
    need(FIXTURES / "contacts" / "classic-269.safetensors", DATASET / "constants" / "269.safetensors")
    from data import Contacts, Episode, read_safetensors
    a, _ = read_safetensors(FIXTURES / "contacts" / "classic-269.safetensors")
    ep = Episode(269, a["state"], a["flags"], a["grab"], a["kicks"])
    ct = Contacts(a["contacts.pairStarts"], a["contacts.pairBodies"], a["contacts.pairData"], a["contacts.flags"])
    c, _ = read_safetensors(DATASET / "constants" / "269.safetensors")
    return ep, ct, c["constants"]


@pytest.fixture(scope="session")
def dataset_root():
    """The local copy of the dataset piles-1 (index, episodes, contacts, constants)."""
    need(DATASET / "index.json")
    return DATASET
