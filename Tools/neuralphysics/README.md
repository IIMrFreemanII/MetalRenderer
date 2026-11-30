# Neural physics, the cloud project

This is the cloud side of the neural rigid-body surrogate: the PyTorch network and its trainer, the ported physics and
the reference solver, all run on Modal's GPUs. The plan is `.claude/plans/neural-shapes-scale.md` (sections "Where each
part runs" and "The cloud project").

## Files

| File | What |
|---|---|
| `requirements.txt` | the pins, the same locally and in the Modal image |
| `modal_app.py` | the Modal app, its Volume and cost estimates; `smoke`, `fetch`, and `train` / `evaluate` stubs |
| `sync.sh` | fixtures and datasets up to the Volume, runs down |
| `.gitignore` | `__pycache__/`, `.pytest_cache/` |
| `model.py` | the network (P0 step 2) |
| `features.py` | the network's inputs (P0 step 2) |
| `data.py` | episodes in memory, batches (P0 step 2) |
| `tests/` | pytest (P0 step 2) |

## Locally

Reuse `~/.venvs/neuralrender`, which has the same pins (`requirements.txt` makes a fresh one).

```bash
PYTHONDONTWRITEBYTECODE=1 ~/.venvs/neuralrender/bin/python -m pytest -p no:cacheprovider Tools/neuralphysics/tests -q
```

## On Modal

Each paid entrypoint prints its estimate (`about $X (Y GPU-hours on <gpu>)`) and starts only with `--confirm`. `fetch`
is free.

```bash
modal run Tools/neuralphysics/modal_app.py::smoke --confirm
modal run --detach Tools/neuralphysics/modal_app.py::train --args "--data pilot --run first" --confirm   # P0 step 3
modal run Tools/neuralphysics/modal_app.py::evaluate --args "--data pilot --run first" --confirm         # P0 step 3
modal run Tools/neuralphysics/modal_app.py::fetch --run first      # to ~/MetalRendererNeuralPhysics/runs/first-cloud
Tools/neuralphysics/sync.sh fixtures
Tools/neuralphysics/sync.sh data <dataset>      # never contacts-probe/
Tools/neuralphysics/sync.sh get first
```

## The Volume `neural-physics`

| Path | What |
|---|---|
| `/vol/fixtures/` | N0's fixtures |
| `/vol/data/<dataset>/` | `episodes/`, `contacts/`, `constants/`, `index.json`, as `~/MetalRendererNeuralPhysics/datasets/<dataset>/` lays them out |
| `/vol/runs/<run>/` | checkpoints, logs, configs, reports |
| `/vol/renders/` | images and videos |

## Data-oriented rules

The cloud code is written as the engine's hot code is. Per-step work over many things runs as batched kernels over flat
arrays, and Python only orchestrates: never a loop over bodies, pairs or contacts. Many worlds step as one batch in a
structure of arrays, with variable-length data as `first`/`count` ranges into shared arrays. Buffers have fixed
capacities, allocated once, and overflow is counted, not silent. Data stays on the GPU, sums run in a fixed order for
determinism, and each milestone proves it with a kernel profile, throughput and memory per body.
