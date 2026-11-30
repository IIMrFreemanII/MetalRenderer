# Neural physics, the cloud project

This is the cloud side of the neural rigid-body surrogate: the PyTorch network and its trainer, the ported physics and
the reference solver, all run on Modal's GPUs. The plan is `.claude/plans/neural-shapes-scale.md` (sections "Where each
part runs" and "The cloud project").

## Files

| File | What |
|---|---|
| `requirements.txt` | the pins, the same locally and in the Modal image |
| `modal_app.py` | the Modal app, its Volume and cost estimates (GPU, cores and memory); `smoke`, `train`, `fetch`, an `evaluate` stub |
| `sync.sh` | fixtures and datasets up to the Volume (through `upload.py`), runs down |
| `upload.py` | uploads in chunks, each committed; a rerun skips files already there, so a stalled upload resumes |
| `.gitignore` | `__pycache__/`, `.pytest_cache/` |
| `model.py` | ContactGNN, parameter for parameter the engine's; `load`/`save` in the app's weights format |
| `features.py` | the network's inputs (GraphWriter's port): batched graphs with the padded incoming table |
| `data.py` | episodes memory-mapped, an LRU of episodes, the Sampler, the normaliser |
| `train.py` | one-step training, the recipe of the engine's trainer; resumes from its latest checkpoint |
| `score.py` | weights files scored on `train.py`'s validation batches, each with its own normaliser |
| `physics/` | the engine's rigid-body step for piles in Warp, many worlds a batch (P1): `layout.py` (worlds files as one structure of arrays), `wmath.py`, `broad.py`, `geometry.py` + `narrow.py`, `colour.py`, `solve.py`, `step.py` |
| `tests/` | pytest |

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
modal run --detach Tools/neuralphysics/modal_app.py::train --args "--data /vol/data/piles-1 --run /vol/runs/first" --confirm
modal run Tools/neuralphysics/modal_app.py::evaluate --args "--data pilot --run first" --confirm         # not yet
modal run Tools/neuralphysics/modal_app.py::fetch --run first      # to ~/MetalRendererNeuralPhysics/runs/first-cloud
Tools/neuralphysics/sync.sh fixtures
Tools/neuralphysics/sync.sh data <dataset>      # never contacts-probe/
Tools/neuralphysics/sync.sh get first
```

`train` copies its dataset from the Volume to the container's disk first (about 25 s for piles-1's 17 GB): the batch
workers' random reads from the Volume left the H100 waiting 30-40 ms a step.

## The physics port (P1)

`NeuralPhysicsTrainer export-worlds` writes what the engine's CPU solver steps for each pile, as raw words, plus
staged traces of its first steps (`--trace 8`; `--substeps` adds every substep and mid-step refresh):

```bash
.build-dev/debug/NeuralPhysicsTrainer export-worlds --fixtures --trace 8                       # 10 worlds
.build-dev/debug/NeuralPhysicsTrainer export-worlds --dataset piles-1 --split test --trace 8   # 102 worlds
```

into `~/MetalRendererNeuralPhysics/worlds/`. `physics.layout.Batch.build([World.load(f), ...])` puts any number of
them into one batch, and `physics.step.Stepper(batch, physics.narrow.narrow_phase).step()` steps them all: the broad
phase over one grid keyed by (world, cell), the narrow phase a thread a pair, Jones-Plassmann colours per world (one
launch a colour over every world), 16 substeps, the settle.

On Warp's CPU device the port is **bit-exact with the engine's CPU solver**: every body after every traced step of
the 10 fixtures and 5 piles-1 worlds (all eight shape kinds, volume grids and cells included), every substep and
every refreshed contact, and a batch of worlds steps as each does alone (`tests/test_step.py`, `tests/test_narrow.py`).
That takes rounding as the engine's release build does it: simd's cross fused per component, a vec4's length summed
as (x²+z²)+(y²+w²), dot products left to right (`wmath.cross3`, `len4`, `fma`). Using plain `wp.cross` instead left
bodies a few mm apart after a colliding step, which is how far a one-ulp nudge of the input moves them too. On CUDA
the compiler may fuse multiply-adds of its own, so there it can only agree within rounding: not run on a GPU yet.

Whole episodes: `physics.commands` applies each episode's commands (shots, blasts, the grab: `commands.*` in the
worlds files, computed by Swift) and `commands.rollout` records rows as `PileScene.record` does. `physics/check.py`
checks a device against the traces, runs the long-run gate and benches:

```bash
python -m physics.check --worlds ~/MetalRendererNeuralPhysics/worlds                     # each traced step vs the CPU
python -m physics.check --worlds DIR --floor ~/MetalRendererNeuralPhysics/datasets/piles-1/episodes   # the gate
python -m physics.check --worlds DIR --bench 64,256,1024                                 # body-steps a second
```

Over 20 piles-1 test episodes the port is bit-exact to row 10, then drifts about 10x less than the chaos floor (the
port against itself nudged 0.1 mm): median 0.46 vs 358 mm at row 60, 56 vs 625 mm at row 600.

## Runs

| Run | What | Validation (score.py) | Cost |
|---|---|---|---|
| gnn-1 (the engine's trainer, MLX on the M4 Max) | 50k steps of piles-1 | rmse dv 0.119, dw·r 0.247 m/s | — |
| cloud-gnn-1 (H100) | gnn-1's recipe | rmse dv 0.117, dw·r 0.245 m/s | about $2.40, with a stopped first try and a speed test |

cloud-gnn-1 took about 20 ms a step (16 graphs of about 3000 bodies and 9000 contacts), with the data keeping up. The
backward of the incoming sums is a gather (`model._TableSum`): autograd's own adds every padding cell into one row, one
after another on the GPU, which took 110 ms a step. The engine loads its weights (`NeuralPhysicsTrainer bench-network
--weights`): float32 within 5e-6 of the module, float16 within 1.3e-2.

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
