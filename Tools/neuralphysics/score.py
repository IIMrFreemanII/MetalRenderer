"""Scores weights files on train.py's validation batches (8 fixed batches of the val split, Sampler seed 12345, no
noise), each with its own normaliser: the masked MSE in normalised units and the rmse of dv and dw·r in m/s. So a cloud
run and an engine run (the Swift trainer's gnn-1) are compared on the same graphs.

    python score.py --data ~/MetalRendererNeuralPhysics/datasets/piles-1 A.safetensors [B.safetensors ...]
"""
from __future__ import annotations

import argparse
from pathlib import Path

import torch

import data as data_lib
import features
import model as model_lib
import train


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--data", required=True)
    p.add_argument("--batches", type=int, default=8)
    p.add_argument("--graphs", type=int, default=16)
    p.add_argument("weights", nargs="+")
    a = p.parse_args()
    dataset = data_lib.Dataset(str(Path(a.data).expanduser()))
    sampler = data_lib.Sampler(dataset, "val", a.graphs, seed=12345)
    picks = [sampler.next_picks() for _ in range(a.batches)]
    for w in a.weights:
        model, _, normaliser = model_lib.load(Path(w).expanduser())
        model.eval()
        batches = []
        for ps in picks:
            keys = sorted({q[0] for q in ps})
            batches.append(features.build_graphs({k: dataset.episode(k) for k in keys},
                                                 {k: dataset.contacts(k) for k in keys},
                                                 {k: dataset.constants(k) for k in keys},
                                                 [(q[0], q[1]) for q in ps], scale=normaliser))
        v, dv, dw = train.validate(model, batches, torch.tensor(normaliser["targetStd"], dtype=torch.float32))
        print(f"{w}: val loss {v:.4f}  rmse dv {dv:.4f} m/s  rmse dw·r {dw:.4f} m/s")


if __name__ == "__main__":
    main()
