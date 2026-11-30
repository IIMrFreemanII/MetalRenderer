import json

import numpy as np
import torch

from conftest import ROWS
from model import ContactGNN, incoming_csr, load, save, segment_sum
from data import read_safetensors


def _graph(arrays, t):
    return (arrays[f"graph.{t}.nodes"], arrays[f"graph.{t}.edges"], arrays[f"graph.{t}.senders"],
            arrays[f"graph.{t}.receivers"], arrays[f"graph.{t}.output"])


def test_keys_are_the_swift_names(weights_path):
    arrays, _ = read_safetensors(weights_path)
    model, config, _ = load(weights_path)
    assert set(model.state_dict().keys()) == set(arrays.keys())
    for k, v in model.state_dict().items():
        assert tuple(v.shape) == arrays[k].shape, k  # [out, in] as the file's


def test_matches_gnninference_on_fixtures(weights_path, graphs_file):
    arrays, _ = graphs_file
    model, _, _ = load(weights_path)
    model.eval()
    worst = 0.0
    with torch.no_grad():
        for t in ROWS:
            nodes, edges, senders, receivers, output = _graph(arrays, t)
            out = model(torch.from_numpy(np.array(nodes)), torch.from_numpy(np.array(edges)),
                        torch.from_numpy(np.array(senders)).long(), torch.from_numpy(np.array(receivers)).long())
            d = float(np.abs(out.numpy() - np.array(output)).max())
            print(f"row {t}: max abs difference {d:.3e}")
            worst = max(worst, d)
    print(f"worst max abs difference against GNNInference: {worst:.3e}")
    assert worst < 3e-5, f"max abs difference {worst:.3e}"


def test_save_load_round_trip(weights_path, tmp_path):
    model, config, normaliser = load(weights_path)
    out = tmp_path / "w.safetensors"
    save(model, config, normaliser, out)
    model2, config2, normaliser2 = load(out)
    assert config2 == config and normaliser2 == normaliser
    a, meta_a = read_safetensors(weights_path)
    b, meta_b = read_safetensors(out)
    assert set(a) == set(b)
    for k in a:
        assert np.array_equal(np.array(a[k]), np.array(b[k])), k
    assert json.loads(meta_a["config"]) == json.loads(meta_b["config"])
    assert json.loads(meta_a["normaliser"]) == json.loads(meta_b["normaliser"])
    assert meta_b["kind"] == meta_a["kind"] and meta_b["format"] == meta_a["format"]
    assert set(meta_a) == set(meta_b)
    # saving what was loaded again gives the same tensors and metadata (the header's key order is the library's)
    out2 = tmp_path / "w2.safetensors"
    save(model2, config2, normaliser2, out2)
    c, meta_c = read_safetensors(out2)
    assert meta_c == meta_b
    assert all(np.array_equal(np.array(b[k]), np.array(c[k])) for k in b)


def test_two_forwards_same_bits(weights_path, graphs_file):
    arrays, _ = graphs_file
    model, _, _ = load(weights_path)
    nodes, edges, senders, receivers, _ = _graph(arrays, 30)
    args = (torch.from_numpy(np.array(nodes)), torch.from_numpy(np.array(edges)),
            torch.from_numpy(np.array(senders)).long(), torch.from_numpy(np.array(receivers)).long())
    with torch.no_grad():
        a, b = model(*args), model(*args)
    assert torch.equal(a, b)


def test_segment_sum_in_edge_order():
    recv = torch.tensor([2, 0, 2, 1, 2, 0])
    e = torch.arange(12, dtype=torch.float32).reshape(6, 2)
    starts, inc = incoming_csr(recv, 4)
    assert starts.tolist() == [0, 2, 3, 6, 6]
    assert inc.tolist() == [1, 5, 3, 0, 2, 4]  # per receiver, the edges in their own order
    s = segment_sum(e, recv, starts, inc, 4)
    ref = torch.zeros(4, 2).index_add(0, recv, e)
    assert torch.allclose(s, ref) and s[3].abs().sum() == 0


def test_no_edges():
    m = ContactGNN(width=32, rounds=2)
    out = m(torch.zeros(5, 41), torch.zeros(0, 19), torch.zeros(0, dtype=torch.long), torch.zeros(0, dtype=torch.long))
    assert out.shape == (5, 6)
