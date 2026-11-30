"""features.Graph.incoming_table: the model's incoming sums over the table made on the worker give the same bits as
the table it builds itself (segment_sum), and the training batches' graphs carry it."""
import numpy as np
import pytest
import torch

import data
import features
import model as model_lib


def test_table_gives_the_same_bits(dataset_root):
    ds = data.Dataset(dataset_root)
    sampler = data.Sampler(ds, "train", 4, seed=5)
    picks = sampler.next_picks()
    keys = sorted({p[0] for p in picks})
    g = features.build_graphs({k: ds.episode(k) for k in keys}, {k: ds.contacts(k) for k in keys},
                              {k: ds.constants(k) for k in keys}, [(p[0], p[1]) for p in picks])
    n, e = g.nodes.shape[0], g.edges.shape[0]
    assert g.incoming_table.shape[0] == n
    # every edge once, padding is e
    ids = g.incoming_table[g.incoming_table < e]
    assert sorted(ids.tolist()) == list(range(e))
    torch.manual_seed(0)
    m = model_lib.ContactGNN(32, 2)
    with torch.no_grad():
        a = m(g.nodes, g.edges, g.senders, g.receivers, g.incoming_starts, g.incoming)
        b = m(g.nodes, g.edges, g.senders, g.receivers, g.incoming_starts, g.incoming, g.incoming_table)
    assert torch.equal(a, b)
