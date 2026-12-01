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
| `finetune.py` | rollout fine-tuning on the port's network rollouts (P1 step 5): groups of worlds, MLX's Adam, validation, checkpoints |
| `validate.py` | the port's drop / settled / rest validation of a checkpoint (Finetune.swift's `validate`, RestTest.swift's `restTest`) |
| `losses.py` | fine-tuning's corrective targets, item weights, Huber loss and penetration penalty |
| `score.py` | weights files scored on `train.py`'s validation batches, each with its own normaliser |
| `physics/` | the engine's rigid-body step for piles in Warp, many worlds a batch (P1): `layout.py` (worlds files as one structure of arrays), `wmath.py`, `broad.py`, `geometry.py` + `narrow.py`, `colour.py`, `solve.py`, `step.py` (begin, solve, end), `commands.py`, `contacts.py` (StepContacts), `rollout.py` (a network's rollout), `check.py` |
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
modal run --detach Tools/neuralphysics/modal_app.py::finetune --args "--from /vol/runs/gnn-2/checkpoints/10000.safetensors --data /vol/data/piles-1 --run /vol/runs/cloud-rest-a --steps 6000 --rest-share 0.25 --rest-weight 10 --val-every 1000" --confirm
modal run Tools/neuralphysics/modal_app.py::fetch --run first      # to ~/MetalRendererNeuralPhysics/runs/first-cloud
modal run Tools/neuralphysics/modal_app.py::physics --args "--worlds /vol/worlds" --minutes 5 --confirm   # physics/check.py
modal run Tools/neuralphysics/modal_app.py::physics --args "--worlds /vol/worlds --bench 1024 --profile" --gpu H100 --confirm
Tools/neuralphysics/sync.sh fixtures
Tools/neuralphysics/sync.sh worlds              # export-worlds' files, to /vol/worlds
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
bodies a few mm apart after a colliding step, which is how far a one-ulp nudge of the input moves them too.

**On CUDA it is bit-exact too:** on an L4, every body after every traced step of all 112 worlds files (the fixtures and
piles-1's 102 test worlds) is what Warp's CPU device gives, bit for bit. Of the 112, 108 equal the engine's CPU solver
throughout; in 4 (piles-1 579, 619, 959, 979), 1 to 3 bodies differ by a few ulps in steps 5-7 (at most 0.001 mm), on
both devices: the rare angular-kick difference also seen in seed 739, the port's and not CUDA's. Every kernel module
sets `wmath.MODULE_OPTIONS`: `fuse_fp` off (NVRTC fuses multiply-adds across statements unless told not to; Warp's
code puts each operation in its own statement, so clang on the CPU never does) and `enable_backward` off.

CUDA compile traps, each a run that stopped at its time limit: NVRTC took over 10 minutes on the narrow phase when the
SDF evaluator was inlined into every call (collide's fixed loops, unrolled by Warp, made about 140 distances; Warp's
LLVM path took 4.5 s on the same source). Each narrow kernel now has one `distance` and one `gradient` call site (A's
and B's samples share a path; the refine is one loop of half-steps; the gradient's four taps are a `while` loop, which
Warp doesn't unroll, unlike fixed `range` loops up to 16), and the modules compile in about 20 s on an L4. The compiled
kernels are kept on the Volume (`/vol/warp-cache`), so a later run loads them in seconds. Before a GPU run, NVRTC's
time on new code can be measured on a CPU-only container: it needs no GPU (`ptxas -v` from the `nvidia-cuda-nvcc` pip
package gives each kernel's registers and spills).

**Throughput** (`check.py --bench ... --profile`, 20 steps from each world's traced start, worlds repeated to fill the
batch; about 183 bodies a world):

| GPU | worlds | bodies | ms a step | M body-steps/s | 600-step episodes a GPU-hour | $ an episode |
|---|---:|---:|---:|---:|---:|---:|
| L4 | 64 | 13,449 | 29 | 0.47 | | |
| L4 | 1,024 | 187,752 | 110 | 1.71 | 56,000 | 0.000014 |
| H100 | 64 | 13,449 | 14 | 0.96 | | |
| H100 | 1,024 | 187,752 | 47 | 4.04 | | |
| H100 | 4,096 | 741,333 | 179 | 4.15 | 138,000 | 0.000029 |

The L4 is about 2x cheaper a body-step; piles-1's 1020 episodes are about a minute of it. Warp's CPU device, one core,
does about 0.035 M. Per step on the H100 at 4096 worlds: the narrow phase's samples 46 ms, refine 32 ms, manifold 25 ms;
the substeps' pushes and kicks (512 launches of one colour each) 35 ms; the broad phase's pairs 17 ms. Small batches
are bound by the host (716 launches and two read-backs a step: at 64 worlds the GPU is busy 16 of 29 ms on the L4).

How the narrow phase got there, each step measured on an L4 at 1024 worlds (ms a step, from 1,921): a thread per sample
for the distances, then a thread per pair adding them up in the samples' order, so the contacts stay bit-exact (one
thread per pair walking every sample, as the CPU does, kept warps waiting on the slowest pair); the manifold in
registers (every row loop fixed and unrolled, no index by a variable: it was in local memory, copied at every add);
each slot's entry written once instead of a binary search; the later stages over a list of the collided entries (16
entries a body, a few collide); the SDF evaluator inline (out of line, every call copied the 1.3 KB `Geometry` struct
through local memory: the refine fell from 187 to 11 ms at 256 worlds) -> 417 ms; `fmaf` instead of fma emulated in
float64, which the L4 runs at 1/64 of float32's rate and every cross product and rotation used -> 110 ms.

Whole episodes: `physics.commands` applies each episode's commands (shots, blasts, the grab: `commands.*` in the
worlds files, computed by Swift) and `commands.rollout` records rows as `PileScene.record` does. `physics/check.py`
checks a device against the traces, runs the long-run gate and benches:

```bash
python -m physics.check --worlds ~/MetalRendererNeuralPhysics/worlds                     # each traced step vs the CPU
python -m physics.check --worlds DIR --floor ~/MetalRendererNeuralPhysics/datasets/piles-1/episodes   # the gate
python -m physics.check --worlds DIR --bench 64,256,1024                                 # body-steps a second
```

The long-run gate, on CUDA (L4), over all 103 piles-1 test episodes: the port against the engine's recordings beside
the port against itself nudged 0.1 mm (the chaos floor), median (p99) over bodies:

| row | port vs CPU | nudged port vs port |
|---:|---:|---:|
| 10 | 0 mm (0 mm; 99.7% bit-equal) | 0.17 mm (234 mm) |
| 60 | 0 mm (693 mm) | 327 mm (1,885 mm) |
| 300 | 26 mm (3,848 mm) | 540 mm (8,857 mm) |
| 600 | 29 mm (6,138 mm; 45.5% bit-equal) | 551 mm (16,858 mm) |

About 20x inside the floor at rows 300 and 600: the drift grows, chaotically, from the rare few-ulp differences.

### Network rollouts on the port

A network steps the piles in place of the solver's substeps, as the app's `Rollout` does (Sources/NeuralPhysics/
Rollout.swift): `physics.rollout.Rollout(batch, stepper, model, normaliser)` with `fresh` (the worlds as built) or
`from_rows` (an episode's row: `Rollout.add`), then `step()`: `Stepper.begin()` (the CPU's beginStep, waking applied),
`contacts.collect` (`StepContacts`: each owned pair's deepest contact, count-scan-write on the device), the window's
poses, the graphs (features.py's `assemble` over every world's flat arrays), the network, the moves (`moveBodies`, a
kernel), the grab's hold (16 `solve.hold_once`), `Stepper.end()`, the next row's commands and the velocity window
advanced (step velocities plus the row's kicks). `solver_step` is the same with the solver's substeps. The worlds files
carry each body's network constants (`constants`, export-worlds).

Checked against the engine (`tests/test_contacts.py`, `tests/test_rollout_graphs.py`):
- the contacts on every 5th recorded row of classic-269 equal `StepContacts.find`'s bit for bit;
- the port's solver run of classic-269 with the window kept gives the app's graphs (fixtures/graphs.safetensors) within
  1.9e-6 at all six rows (the state bit-exact over 481 steps), and the network's output on them within 3.6e-6;
- the true motion as the network's output replays all-300002 (43 bodies, a blast at row 86) for 200 steps within
  1.5e-8 m, sleep flags equal (RolloutTests' check);
- a network rollout of piles-1-239 holds its grab: the anchor within 2.5 cm of the target.

The graphs are assembled on the host (the port's state read back once a step); a device assembly can come when
fine-tuning's profile asks for it.

## Rollout fine-tuning (P1 step 5)

`finetune.py` is the engine's `finetune` (Sources/NeuralPhysicsTrainer/Finetune.swift) on the port: each step a group of
16 training episodes' worlds (one `layout.Batch` with its Stepper and Rollout, buffers sized once) is loaded at random
rows (per-world rows and wake), unrolled k network steps by the network itself (no gradient; one k in 0..depth for the
whole step, the depth growing 4 to 16 over the run), then one step is trained toward each episode's true next row
(`losses.corrective_targets`) with the Huber loss plus a penetration penalty, the gradient's norm clipped to 1, a cosine
rate, and MLX's Adam (no bias correction: what the Mac's runs used). 8 groups are built at the start; every 64 steps the
oldest is rebuilt with episodes not in use. Rest items (`--rest-share`) start from a settled row of an episode's last
`--rest-rows`, sleepers woken, velocities zeroed. Flags are Swift's names in kebab case with its defaults (plus
`--groups`, `--rebuild-every`, `--worlds`, `--val-episodes`, `--rest-episodes`); `rest-a`'s recipe:

```bash
python finetune.py --from ~/MetalRendererNeuralPhysics/runs/gnn-2/checkpoints/10000.safetensors \
    --data ~/MetalRendererNeuralPhysics/datasets/piles-1 --worlds ~/MetalRendererNeuralPhysics/worlds/piles-1 \
    --run /tmp/rest-a-cloud --steps 6000 --rest-share 0.25 --rest-weight 10 --val-every 1000
```

`<run>/log.jsonl` has Swift's keys (step, loss, huber, penetration, depth, dropped, lr, msPerStep) plus meanK, atRest,
restItems and the time split per step (msRolloutPhysics: load, begin, move, finish; msFeatures: graphs and targets;
msNetwork: the unroll's predicts; msTrain: forward, backward, optimiser), and the validation's keys (valDrop10,
valRest60, valRest120, restSpeed, restTurning, restAsleep, restDrift, restEpisodes, restSkipped) at step 0, every
`--val-every` and the end. Checkpoints `<run>/checkpoints/<step>.safetensors` (model.save) and `<step>-optimizer.pt`
every `--checkpoint-every` and at the end, `latest.txt`; SIGINT or SIGTERM finish the step, write a checkpoint and stop.

`validate.py` is the validation alone (gate 1: the port against the Mac's numbers for the same weights):

```bash
python validate.py --checkpoint <weights> --data <dataset> --worlds <worlds folder> [--device cpu]
```

On the Mac's CPU (Warp CPU device, 9 s), the port's validation of the Mac's weights against the Mac engine's
(`runs/*/log.jsonl`):

| | drop 10 | settled 60 | settled 120 | rest asleep 2 s | speed mm/s | turning | drift mm |
|---|---:|---:|---:|---:|---:|---:|---:|
| gnn-2 (step 10000), engine | 0.4827 | 0.0489 | 0.1363 | 79.2% | 7.23 | 28.3% | 9.13 |
| gnn-2, port | 0.4834 | 0.0494 | 0.1380 | 79.0% | 7.23 | 28.6% | 9.25 |
| rest-a (step 6000), engine | 0.4824 | 0.0453 | 0.1329 | 99.3% | 1.82 | 31.0% | 2.13 |
| rest-a, port | 0.4833 | 0.0456 | 0.1351 | 99.2% | 1.90 | 32.1% | 2.3 |

**rest-a reproduced in the cloud (run A, 2026-11-30).** gnn-2 fine-tuned with rest-a's recipe on an L4 each, seeds 7
and 8 (`/vol/runs/cloud-rest-a-s7`, `-s8`), validated on the port at step 6000; one-step rmse from `score.py`:

| | drop 10 | settled 60 | settled 120 | rest asleep 2 s | speed mm/s | turning | drift mm | rmse dv | rmse dw·r |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| rest-a (the Mac's), port | 0.4833 | 0.0456 | 0.1351 | 99.2% | 1.9 | 32.1% | 2.3 | 0.1249 | 0.2534 |
| cloud seed 7 | 0.4928 | 0.0460 | 0.1324 | 99.0% | 1.9 | 34.0% | 2.4 | 0.1256 | 0.2550 |
| cloud seed 8 | 0.4765 | 0.0451 | 0.1328 | 99.2% | 1.8 | 25.1% | 2.1 | 0.1253 | 0.2548 |
| gnn-2 (the start), port | 0.4834 | 0.0494 | 0.1380 | 79.0% | 7.2 | 28.6% | 9.2 | 0.1251 | 0.2551 |

Both seeds are within the gate (drop 10 within 5%, settled within 15%, asleep at least 97%, speed and drift at most
1.5x, rmse within 5%); rest-a lies between them on drop 10 and settled 60. The run's validations track rest-a's own on
the Mac at every 1000 steps. A step took 148 and 169 ms on average (mean unroll 5.0): graph assembly on the host 43 ms,
physics 22, the unroll's network 29, the training step 32, group rebuilds (~3.5 s each, every 64 steps) the rest; 6000
steps in 15-17 min, $0.50 for both seeds. Next for speed: graph assembly on the device, and groups built off the
training thread.

**The whole chain in the cloud (run B, 2026-11-30).** cloud-gnn-1 (P0) fine-tuned with gnn-2's recipe (10,000 steps,
no rest items, `/vol/runs/cloud-gnn-2`), then with rest-a's (6,000 steps, `/vol/runs/cloud-rest-a-chain`), seed 7, one
L4 each, about 44 min and $0.59:

| | drop 10 | settled 60 | settled 120 | rest asleep 2 s | speed mm/s | drift mm | rmse dv | rmse dw·r |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| gnn-1 (the Mac's), port | 0.4781 | 0.0724 | 0.2122 | 69.0% | 10.3 | 17.6 | 0.1187 | 0.2470 |
| cloud-gnn-1 | 0.4776 | 0.0755 | 0.2108 | 61.0% | 10.8 | 18.3 | 0.1170 | 0.2451 |
| gnn-2 (the Mac's), port | 0.4834 | 0.0494 | 0.1380 | 79.0% | 7.2 | 9.2 | 0.1251 | 0.2551 |
| cloud-gnn-2 | 0.4590 | 0.0500 | 0.1406 | 74.6% | 7.7 | 10.1 | 0.1243 | 0.2526 |
| rest-a (the Mac's), port | 0.4833 | 0.0456 | 0.1351 | 99.2% | 1.9 | 2.3 | 0.1249 | 0.2534 |
| cloud-rest-a-chain | 0.4558 | 0.0432 | 0.1216 | 97.4% | 2.0 | 2.5 | 0.1247 | 0.2544 |

Each stage lands where the Mac's did: the chain's network is more accurate than rest-a on the drop and settled piles (5
to 10%), a little less restful (97.4% asleep at 2 s, rest-a 99.2%), and equal one step ahead. Without rest items
(gnn-2's recipe) the rest numbers swing from validation to validation (35-77% asleep); the rest stage settles them.
Two Modal traps seen in both runs: an app can outlive its client's "App completed" (stop it with `modal app stop -y
<id>`), and a container can wait minutes before its function starts.

On Modal: `modal_app.py::finetune` (L4 by default; `--minutes` is what the estimate assumes, the container stops at
twice that), the dataset's episodes, constants and index staged to the container's disk, worlds from
`/vol/worlds/piles-1`, the Volume committed at every checkpoint.

## Explosion suite (P2)

A network's rollouts against the port's own solver on six sets (plan `.claude/plans/neural-p2.md`): `usual` (the
dataset's 100 test piles, 4 rollouts each: as recorded and 3 nudged 0.1 mm), `far` (its 20 far piles, x4), `mixed`
(2000, seeds 400000-401999), `heldOut` (400, 402000-402399), `big` (500 tiled piles, 403000-403499) and `blasts` (200,
404000-404199; from row 240, 360 steps). The truth of a pile is the port's solver from row 0; the Mac's explosion rule
(a body over the top speed, or outside the arena, where the truth's isn't, or a non-finite move) is checked every row
on the device; a pile whose truth itself breaks has a "port break" (the floor). Errors (position / radius, rotation in
degrees) are taken at the horizons over bodies enabled in the truth, rollout 0; for usual and far the truth nudged 0.1
mm against the truth is the chaos floor. The worlds: `<worlds>/piles-1/piles-1-<seed>.safetensors` (the dataset's) and
`<worlds>/suite/<set>-<seed>.safetensors` (`export-worlds --suite`).

A shard (`suite.py`) is a list of piles of one set, run as batches of at most `--batch-bodies` network bodies (150,000):
the truth batch first (a break-flag kernel a row into a device uint8 buffer), then the network's, with a kernel a row
marking exploded worlds. Only the horizons' poses and the per-world marks are read back. It writes
`<out>/<set>/<shard>.json`.

Locally (any device; a Mac's CPU runs the small tries):

    python suite.py --weights W.safetensors --sets usual,far --worlds ~/MetalRendererNeuralPhysics/worlds \
        --data ~/MetalRendererNeuralPhysics/datasets/piles-1 --out DIR [--nudges K] [--shard-piles N] \
        [--limit N] [--steps N] [--rest]
    python report.py DIR              # DIR/report.md and DIR/suite.json, printed

`--limit` takes the first N piles of each set and `--steps` shortens the run (for tries); `--rest` adds
`validate.rest_test` on the dataset's test piles (`DIR/rest.json`). On Modal, one L4 runs a shard, at most 16 at once:

    modal run Tools/neuralphysics/modal_app.py::suite --weights /vol/runs/<run>/checkpoints/<step>.safetensors \
        --sets usual,far [--run NAME] [--nudges K] [--shard-piles N] [--minutes 30] [--confirm]
    modal volume get --force neural-physics /suites/<run> ~/MetalRendererNeuralPhysics/suites/<run>
    python Tools/neuralphysics/report.py ~/MetalRendererNeuralPhysics/suites/<run>

It prints the plan (shards a set, body-steps) and an estimate (1.7 M truth and 1.0 M network body-steps/s on an L4, 2
minutes to start a container) and runs only with `--confirm`; a container is stopped at twice `--minutes`. With
`usual`, the rest test runs too (as one more item). `report.py` is the standard library only: per set the explosions
and the port's breaks with exact 95% Poisson (Garwood) intervals, the errors (mean, median, p90 over piles), the chaos
floor (the first 16 piles, as the Mac averaged, and all), per-kind tables (mixed, heldOut), the rest test, the
throughput; for usual and far a history block against rest-a on the Mac (errors within 10%, rates by a two-sided
conditional binomial test, p >= 0.05) with PASS or FAIL for each check. `tests/test_suite.py` runs a shard of two small
worlds, a planted break and the statistics on the CPU.

The free gate on the Mac CPU (`--sets usual,far --steps 10 --nudges 1`, under a minute) reproduces rest-a's Mac report
to the printed digits: position error / radius at 1 and 10 steps 0.041 / 0.495 usual (Mac 0.041 / 0.495), 0.048 /
0.619 far (0.048 / 0.619); the chaos floor 0.007 / 0.290 and 0.007 / 0.286 (0.008 / 0.302, 0.007 / 0.301). The suite's
worlds (`export-worlds --suite mixed|heldOut|big|blasts --seeds A..B`, ~3,100 files, ~7.3 GB: a mixed pile's rock grids
are ~2.3 MB) go to `/vol/worlds/suite/`.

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
| `/vol/worlds/` | `export-worlds`' files (`sync.sh worlds`): `piles-1/` and `suite/` |
| `/vol/suites/<run>/` | the explosion suite's JSON, `<set>/<shard>.json` |
| `/vol/warp-cache/` | Warp's compiled kernels, per GPU kind |
| `/vol/renders/` | images and videos |

## Data-oriented rules

The cloud code is written as the engine's hot code is. Per-step work over many things runs as batched kernels over flat
arrays, and Python only orchestrates: never a loop over bodies, pairs or contacts. Many worlds step as one batch in a
structure of arrays, with variable-length data as `first`/`count` ranges into shared arrays. Buffers have fixed
capacities, allocated once, and overflow is counted, not silent. Data stays on the GPU, sums run in a fixed order for
determinism, and each milestone proves it with a kernel profile, throughput and memory per body.
