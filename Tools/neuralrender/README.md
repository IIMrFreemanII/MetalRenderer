# Neural renderer, phase P

This is a cloud proof of concept for a network that renders a whole image from a scene description. A transformer
encodes the room's walls, objects and lights as camera-space tokens. Each pixel's ray then asks it for that pixel's
radiance. The plan is in `.claude/plans/neural-rendering.md`.

## Files

| File | What |
|---|---|
| `rooms.py` | random room specs (`generate(seed, set)`), splits, JSON |
| `tokens.py` | a room and view → tokens [24, 32] + mask |
| `rays.py` | the camera frame and camera-space pixel rays (320x200, 60° vertical fov) |
| `shards.py` | 256 samples (64 rooms x 4 views) per safetensors shard, with the specs beside it |
| `render_mitsuba.py` | Mitsuba 3 path-traced references (8 bounces); builds shards |
| `view.py` | a shard → PNGs and a contact sheet |
| `model.py` | `RayTransformer` (PyTorch, about 8M parameters); optional ray-token geometry bias, hit features and CNN refiner |
| `geometry.py` | ray tests against the tokens: the geometry bias's features, first hits, light visibility, mirror rays |
| `data.py` | shards in RAM, batches of random rays and their reference pixels |
| `train.py` | training; resumes from `last.pt`; `--overfit N` is the capacity check |
| `evaluate.py` | PSNR and SSIM by object count against a mean-image floor, grids, `--bench` |
| `display.py` | the display transform (clamp, then sRGB, as the engine's `plain()` look) and the metrics |
| `modal_app.py` | everything above on Modal's GPUs |
| `VERDICT.md` | phase P's go/no-go: the numbers, what fails, the recommendation |

## Locally

```bash
uv venv --python python3.11 ~/.venvs/neuralrender
uv pip install --python ~/.venvs/neuralrender/bin/python -r Tools/neuralrender/requirements.txt
PYTHONDONTWRITEBYTECODE=1 ~/.venvs/neuralrender/bin/python -m pytest -p no:cacheprovider Tools/neuralrender/tests -q
```

- Mitsuba's `scalar_rgb` works anywhere.
- `metal_ad_rgb` works on this Mac outside Claude Code's sandbox.
- `llvm_ad_rgb` needs libLLVM.

## On Modal

Each paid entrypoint prints its estimate and starts only with `--confirm`. The Volume `neural-rendering` holds
`data/<name>/<set>/` and `runs/<run>/`.

```bash
modal run Tools/neuralrender/modal_app.py::smoke
modal run Tools/neuralrender/modal_app.py::convergence --count 32 --spps 256,1024,4096,16384 --confirm
modal run Tools/neuralrender/modal_app.py::render --name full --set usual --shards 0:160 --confirm   # 4096 spp on L40S, 8 shards a container
modal run --detach Tools/neuralrender/modal_app.py::train --args "--data pilot --run overfit --overfit 64" --steps 5000 --confirm
modal run --detach Tools/neuralrender/modal_app.py::train --args "--data full --run mirror-100k --geometry-bias --hit-features --detail-frac 0.25 --width 384 --dec 2" --steps-per-s 47 --confirm   # the best model (VERDICT.md)
modal run Tools/neuralrender/modal_app.py::evaluate --args "--data pilot --run overfit --bench" --confirm
modal run Tools/neuralrender/modal_app.py::screen --runs x-geom2 --confirm   # SCREEN's short runs in parallel, each evaluated
modal run Tools/neuralrender/modal_app.py::fetch --run overfit
```

- `fetch` copies a run's reports, logs and grids, without its checkpoints, to `~/MetalRendererNeuralRendering/runs/<run>/`.
- Watch a detached training run with `modal app logs neural-rendering`.
