"""ContactGNN in PyTorch: the engine's network (Sources/NeuralPhysics/Model/ContactGNN.swift), parameter for parameter.

The state_dict's keys are the safetensors names the Swift side writes (nodeEncoder.first.weight,
processors.0.edgeUpdate.second.bias, decoderOut.bias, ...), and every Linear weight is [out, in] as in MLX and torch, so
a file round-trips as the identity and the app's GNNWeightPack / NeuralGPUStepper read what `save` writes.

The sum of each node's incoming edges is in a fixed order (no index_add_, whose float adds land in whatever order the
GPU's atomics run): the edges sorted by receiver, each node's in the edges' own order (`GraphTensors.incomingLists`),
gathered into a padded [N, K] table (K the most incoming edges any node has; padding is a zero row) and summed along K.
"""
from __future__ import annotations

import json

import torch
from safetensors import safe_open
from safetensors.torch import save_file
from torch import nn

NODE, EDGE, TARGET = 41, 19, 6
FORMAT = "1"


class GNNBlock(nn.Module):
    """Linear, ReLU, Linear, LayerNorm."""

    def __init__(self, inputs: int, width: int):
        super().__init__()
        self.first = nn.Linear(inputs, width)
        self.second = nn.Linear(width, width)
        self.norm = nn.LayerNorm(width, eps=1e-5)

    def forward(self, x):
        return self.norm(self.second(torch.relu(self.first(x))))


class GNNRound(nn.Module):
    def __init__(self, width: int):
        super().__init__()
        self.edgeUpdate = GNNBlock(3 * width, width)
        self.nodeUpdate = GNNBlock(2 * width, width)


def incoming_csr(receivers: torch.Tensor, n: int):
    """(incoming_starts [N+1], incoming [E]): the edge ids sorted by receiver, stable (so each node's are in the edges'
    order). Same as features.build_graphs' fields."""
    order = torch.argsort(receivers, stable=True)
    counts = torch.bincount(receivers, minlength=n)
    starts = torch.zeros(n + 1, dtype=torch.int64, device=receivers.device)
    starts[1:] = torch.cumsum(counts, 0)
    return starts, order


def segment_sum(e: torch.Tensor, receivers: torch.Tensor, starts: torch.Tensor, incoming: torch.Tensor, n: int):
    """[N, W]: per node the sum of its incoming edges' rows, in a fixed order."""
    E, W = e.shape
    counts = starts[1:] - starts[:-1]
    k = max(int(counts.max().item()), 1)
    table = torch.full((n, k), E, dtype=torch.int64, device=e.device)
    recv_sorted = receivers[incoming]
    rank = torch.arange(E, device=e.device) - starts[recv_sorted]
    table[recv_sorted, rank] = incoming
    padded = torch.cat([e, e.new_zeros(1, W)], dim=0)
    return padded[table].sum(dim=1)


class _TableSum(torch.autograd.Function):
    """padded[table].sum(1) forward; backward, each edge's gradient is its receiver's (every edge is in the table once):
    a gather. Autograd's own backward of the gather adds every padding cell into one row, which the GPU does one after
    another (about 30k cells a batch, 8 rounds: most of a 100 ms step on an H100)."""

    @staticmethod
    def forward(ctx, e, table, receivers):
        ctx.save_for_backward(receivers)
        padded = torch.cat([e, e.new_zeros(1, e.shape[1])], dim=0)
        return padded[table].sum(dim=1)

    @staticmethod
    def backward(ctx, grad):
        (receivers,) = ctx.saved_tensors
        return grad[receivers], None, None


def segment_sum_table(e: torch.Tensor, table: torch.Tensor, receivers: torch.Tensor | None = None):
    """[N, W]: segment_sum with the padded table made beforehand (features.Graph.incoming_table): one gather and a sum,
    nothing read back from the GPU. The same order, so the same bits. With `receivers`, the backward is a gather."""
    if receivers is not None:
        return _TableSum.apply(e, table, receivers)
    padded = torch.cat([e, e.new_zeros(1, e.shape[1])], dim=0)
    return padded[table].sum(dim=1)


class ContactGNN(nn.Module):
    def __init__(self, width: int = 128, rounds: int = 8):
        super().__init__()
        self.config = {"width": width, "rounds": rounds}
        self.width = width
        self.nodeEncoder = GNNBlock(NODE, width)
        self.edgeEncoder = GNNBlock(EDGE, width)
        self.processors = nn.ModuleList([GNNRound(width) for _ in range(rounds)])
        self.decoderHidden = nn.Linear(width, width)
        self.decoderOut = nn.Linear(width, TARGET)
        self.contacts = None  # the file's "contacts" metadata, when it has one

    def forward(self, nodes, edges, senders, receivers, incoming_starts=None, incoming=None, incoming_table=None):
        """Normalised outputs [N, 6]. nodes [N,41], edges [E,19] (no extra zero row), senders/receivers [E] int64.
        With `incoming_table` (features.Graph's) the incoming sums read nothing back from the GPU."""
        n = nodes.shape[0]
        h = self.nodeEncoder(nodes)
        if edges.shape[0] == 0:
            zeros = h.new_zeros(n, self.width)
            for r in self.processors:
                h = h + r.nodeUpdate(torch.cat([h, zeros], dim=-1))
        else:
            if incoming_starts is None or incoming is None:
                incoming_starts, incoming = incoming_csr(receivers, n)
            e = self.edgeEncoder(edges)
            for r in self.processors:
                e = e + r.edgeUpdate(torch.cat([e, h[senders], h[receivers]], dim=-1))
                summed = (segment_sum_table(e, incoming_table, receivers) if incoming_table is not None
                          else segment_sum(e, receivers, incoming_starts, incoming, n))
                h = h + r.nodeUpdate(torch.cat([h, summed], dim=-1))
        return self.decoderOut(torch.relu(self.decoderHidden(h)))


def load(path):
    """(model, config, normaliser) from a surrogate weights file (SurrogateFile's layout). The normaliser is the
    metadata's JSON as a dict of float lists (nodeMean, nodeStd, edgeMean, edgeStd, targetMean, targetStd)."""
    with safe_open(str(path), framework="pt") as f:
        meta = f.metadata() or {}
        tensors = {k: f.get_tensor(k) for k in f.keys()}
    if meta.get("format") != FORMAT:
        raise ValueError(f"{path}: format {meta.get('format')}, expected {FORMAT}")
    if meta.get("kind") != "gnn":
        raise ValueError(f"{path}: kind {meta.get('kind')}, not a gnn")
    config = json.loads(meta["config"])
    normaliser = json.loads(meta["normaliser"])
    model = ContactGNN(config["width"], config["rounds"])
    model.load_state_dict(tensors, strict=True)
    model.contacts = meta.get("contacts")
    return model, config, normaliser


def save(model, config, normaliser, path, contacts=None):
    """Writes what `load` reads and the app's GNNWeightPack reads: the parameters under their Swift names, metadata
    kind / config / normaliser (JSON) / format (and contacts, if given or the loaded file had it)."""
    contacts = contacts if contacts is not None else getattr(model, "contacts", None)
    meta = {"kind": "gnn", "config": json.dumps(config, separators=(",", ":")),
            "normaliser": json.dumps(normaliser, separators=(",", ":")), "format": FORMAT}
    if contacts is not None:
        meta["contacts"] = contacts
    tensors = {k: v.detach().cpu().contiguous() for k, v in model.state_dict().items()}
    save_file(tensors, str(path), metadata=meta)
