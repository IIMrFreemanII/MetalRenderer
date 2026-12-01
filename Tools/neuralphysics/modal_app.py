"""The neural rigid-body surrogate on Modal: data, training and evaluation on NVIDIA GPUs.

Everything paid prints an estimate first and runs only with --confirm. The Volume `neural-physics` (mounted at /vol)
is laid out as:

    /vol/fixtures/                N0's fixtures (uploaded by `sync.sh fixtures`)
    /vol/data/<dataset>/          episodes/, contacts/, constants/ and index.json, as
                                  ~/MetalRendererNeuralPhysics/datasets/<dataset>/ lays them out
    /vol/runs/<run>/              a run's checkpoints, logs, configs and reports
    /vol/renders/                 images and videos
    /vol/worlds/                  the worlds files: piles-1/ (the dataset's piles) and suite/ (the explosion suite's)
    /vol/suites/<run>/            the explosion suite's results: <set>/<shard>.json and rest.json (report.py merges them)

    modal run Tools/neuralphysics/modal_app.py::smoke [--confirm]
    modal run --detach Tools/neuralphysics/modal_app.py::train --args "--data /vol/data/piles-1 --run /vol/runs/cloud-gnn-1" [--gpu H100] [--confirm]
    modal run --detach Tools/neuralphysics/modal_app.py::finetune --args "--from /vol/runs/gnn-2/checkpoints/10000.safetensors --data /vol/data/piles-1 --run /vol/runs/cloud-rest-a --steps 6000 --rest-share 0.25 --rest-weight 10 --val-every 1000" [--confirm]
    modal run Tools/neuralphysics/modal_app.py::suite --weights /vol/runs/cloud-rest-a/checkpoints/6000.safetensors [--sets usual,far] [--run NAME] [--nudges K] [--shard-piles N] [--minutes 30] [--confirm]
    modal run Tools/neuralphysics/modal_app.py::evaluate --args "--data pilot --run first" [--confirm]
    modal run Tools/neuralphysics/modal_app.py::fetch --run first
"""
from __future__ import annotations

import subprocess
import time
from pathlib import Path

import modal

HERE = Path(__file__).resolve().parent
VOL = "/vol"
CODE = "/root/np"

# Modal's list prices, $ per hour (modal.com/pricing, read 2026-11-29). CPU per physical core, memory per GiB.
PRICE = {"L4": 0.80, "A10": 1.10, "L40S": 1.95, "A100-40GB": 2.10, "A100-80GB": 2.50, "H100": 3.95, "H200": 4.54,
         "B200": 6.25, "cpu-core": 0.0472, "mem-gib": 0.0080}

TRAIN_CORES, TRAIN_GIB = 16, 64   # train_remote's container: 14 batch workers, the dataset staged on its disk

app = modal.App("neural-physics")
volume = modal.Volume.from_name("neural-physics", create_if_missing=True)
image = (
    modal.Image.debian_slim(python_version="3.11")
    .uv_pip_install(requirements=[str(HERE / "requirements.txt")])
    .env({"PYTHONDONTWRITEBYTECODE": "1", "PYTHONUNBUFFERED": "1"})
    .add_local_dir(HERE, CODE, ignore=["tests", "**/__pycache__", ".pytest_cache", "*.md", ".gitignore"])
)


# ---------------------------------------------------------------- remote functions

@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=600)
def smoke_remote() -> dict:
    """The GPU, torch on it, a timed matmul and the Volume's top level."""
    import os

    import torch

    # (Plain types only: the result is unpickled where the CLI runs, which has no torch: torch.__version__ is a torch type.)
    out: dict = {"torch": str(torch.__version__), "cuda": bool(torch.cuda.is_available())}
    if out["cuda"]:
        out["gpu"] = torch.cuda.get_device_name(0)
        a = torch.randn(4096, 4096, device="cuda")
        b = torch.randn(4096, 4096, device="cuda")
        for _ in range(3):
            a @ b
        torch.cuda.synchronize()
        t0 = time.time()
        for _ in range(10):
            a @ b
        torch.cuda.synchronize()
        out["matmul_4096_ms"] = round((time.time() - t0) / 10 * 1000, 3)
    out["volume"] = sorted(os.listdir(VOL))
    return out


def _stage(argv: list[str], to: str = "/tmp/data", only: tuple[str, ...] | None = None) -> list[str]:
    """Copies --data from the Volume to the container's own disk (the workers' random reads of a network filesystem
    left an H100 waiting 30-40 ms a step), in parallel, and points --data at the copy. `only`: just these top-level
    names of the dataset folder (e.g. "episodes", "constants", "index.json")."""
    import os
    import shutil
    from concurrent.futures import ThreadPoolExecutor
    if "--data" not in argv:
        return argv
    i = argv.index("--data") + 1
    src = argv[i].rstrip("/")
    dst = f"{to}/{os.path.basename(src)}"
    files = [os.path.join(d, f) for d, _, fs in os.walk(src) for f in fs]
    if only is not None:
        files = [f for f in files if os.path.relpath(f, src).split(os.sep)[0] in only]
    for d in {os.path.dirname(f) for f in files}:
        os.makedirs(d.replace(src, dst, 1), exist_ok=True)
    t0 = time.time()
    with ThreadPoolExecutor(32) as pool:
        list(pool.map(lambda f: shutil.copyfile(f, f.replace(src, dst, 1)), files))
    size = sum(os.path.getsize(f) for f in files)
    print(f"staged {len(files)} files, {size / 1e9:.1f} GB in {time.time() - t0:.0f} s "
          f"({size / 1e9 / max(time.time() - t0, 1e-3):.2f} GB/s) to {dst}", flush=True)
    return argv[:i] + [dst] + argv[i + 1:]


@app.function(image=image, gpu="H100", cpu=TRAIN_CORES, memory=TRAIN_GIB * 1024, volumes={VOL: volume},
              timeout=6 * 3600)
def train_remote(argv: list[str]) -> None:
    """train.py on the GPU, its dataset copied to local disk first; the Volume committed at every checkpoint (so a
    stopped run resumes from its last)."""
    import sys
    sys.path.insert(0, CODE)
    import train as train_lib
    train_lib.main(_stage(argv), on_checkpoint=volume.commit)
    volume.commit()


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=3600)
def physics_remote(argv: list[str]) -> None:
    """physics/check.py on the GPU (the Warp port against the CPU's traces, or its throughput). Warp's compiled kernels
    are kept on the Volume, so only the first run on a GPU kind compiles them."""
    import sys
    import warp as wp
    sys.stdout.reconfigure(line_buffering=True)   # (Warp's own lines too, as they happen)
    wp.config.kernel_cache_dir = f"{VOL}/warp-cache"
    sys.path.insert(0, CODE)
    from physics import check
    try:
        check.main(argv)
    finally:
        volume.commit()


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=3600)
def finetune_remote(argv: list[str]) -> None:
    """finetune.py on the GPU (rollout fine-tuning on the Warp port's rollouts). The dataset's episodes, constants and
    index are staged to the container's disk (not its contacts); the worlds are read from /vol/worlds/piles-1 unless
    --worlds is given; Warp's compiled kernels are kept on the Volume; the Volume is committed at every checkpoint
    (so a stopped run has its last)."""
    import sys
    import warp as wp
    sys.stdout.reconfigure(line_buffering=True)
    wp.config.kernel_cache_dir = f"{VOL}/warp-cache"
    sys.path.insert(0, CODE)
    import finetune as finetune_lib
    argv = _stage(argv, only=("episodes", "constants", "index.json"))
    if "--worlds" not in argv:
        argv = argv + ["--worlds", f"{VOL}/worlds/piles-1"]
    try:
        finetune_lib.main(argv, on_checkpoint=volume.commit)
    finally:
        volume.commit()


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=3600, max_containers=16)
def suite_remote(spec: dict) -> dict:
    """One shard of the explosion suite (suite.py: piles of one set, the truth and the network's rollouts) or the rest
    test (set "rest": the dataset's episodes, constants and index staged to the container's disk first). Its JSON is
    written to /vol/suites/<run>/<set>/<shard>.json (rest: /vol/suites/<run>/rest.json) and the Volume committed; the
    summary returned is plain types."""
    import sys
    import warp as wp
    sys.stdout.reconfigure(line_buffering=True)
    wp.config.quiet = True
    wp.config.kernel_cache_dir = f"{VOL}/warp-cache"
    sys.path.insert(0, CODE)
    import suite as suite_lib
    if spec["set"] == "rest":
        spec = {**spec, "data": _stage(["--data", spec["data"]], only=("episodes", "constants", "index.json"))[1]}
    t0 = time.time()
    result = suite_lib.run(spec)
    path = suite_lib.write_result(spec, result)
    volume.commit()
    out: dict = {"set": spec["set"], "shard": spec.get("shard", "rest"), "seconds": round(time.time() - t0, 1),
                 "path": str(path)}
    if spec["set"] == "rest":
        out["episodes"] = result["result"]["episodes"]
    else:
        t = result["timing"]
        out.update({"gpu": result["gpu"], "piles": len(result["piles"]), "rollouts": len(result["rollouts"]),
                    "explosions": sum(1 for x in result["rollouts"] if x["exploded_row"] is not None),
                    "port_breaks": sum(1 for p in result["piles"] if p["port_breaks"]),
                    "truth_mbs": round(t["truth_body_steps"] / 1e6 / max(t["truth_s"], 1e-9), 3),
                    "network_mbs": round(t["network_body_steps"] / 1e6 / max(t["network_s"], 1e-9), 3),
                    "build_s": round(t["build_s"], 1)})
    return out


# ---------------------------------------------------------------- local entrypoints

def _estimate(what: str, hours: float, gpu: str, containers: int = 1, cores: int = 0, gib: int = 0) -> float:
    cost = hours * containers * (PRICE[gpu] + cores * PRICE["cpu-core"] + gib * PRICE["mem-gib"])
    extra = f", {containers} containers" if containers != 1 else ""
    print(f"{what}: about ${cost:.2f} ({hours:.2f} GPU-hours on {gpu}{extra})")
    return cost


def _confirmed(confirm: bool) -> bool:
    if not confirm:
        print("estimate only: run again with --confirm to start it")
    return confirm


@app.local_entrypoint()
def smoke(confirm: bool = False) -> None:
    """About 2 minutes on an L4: torch, the GPU, a matmul and the Volume's listing."""
    _estimate("smoke", 2 / 60, "L4")
    if not _confirmed(confirm):
        return
    for k, v in smoke_remote.remote().items():
        print(f"{k}: {v}")


# The step time the estimate assumes on each GPU (ms, 16 graphs a batch of piles-1, ContactGNN 128 x 8). H100: 11 ms
# measured (speed-test-1, the GPU's part); the others guessed from it. The M4 Max's MLX trainer took 24 ms.
STEP_MS = {"H100": 11.0, "A100-80GB": 16.0, "L40S": 20.0, "L4": 40.0}


@app.local_entrypoint()
def train(args: str = "", gpu: str = "H100", confirm: bool = False) -> None:
    """train.py's flags in `args`, paths on the Volume: --data /vol/data/<dataset> --run /vol/runs/<run>. A run that
    exists resumes from its latest checkpoint. Run it with `modal run --detach` so closing the terminal doesn't stop it."""
    import shlex
    argv = shlex.split(args)
    steps = int(argv[argv.index("--steps") + 1]) if "--steps" in argv else 50_000
    hours = steps * STEP_MS[gpu] / 1000 / 3600 + 0.1   # (+ start, staging, the normaliser's fit, validation, checkpoints)
    _estimate(f"train {steps} steps (assuming {STEP_MS[gpu]:.0f} ms a step)", hours, gpu, cores=TRAIN_CORES, gib=TRAIN_GIB)
    if not _confirmed(confirm):
        return
    train_remote.with_options(gpu=gpu).remote(argv)


@app.local_entrypoint()
def physics(args: str = "--worlds /vol/worlds", gpu: str = "L4", minutes: float = 10, confirm: bool = False) -> None:
    """physics/check.py's flags in `args` (worlds uploaded by `sync.sh worlds` are at /vol/worlds): the port on a GPU
    against the CPU's traces, or `--bench 64,256,1024` for its throughput. `minutes`: what the estimate assumes; the
    container is stopped at twice that, so a slow run costs at most twice the estimate."""
    import shlex
    _estimate(f"physics check ({minutes:.0f} min)", minutes / 60, gpu)
    if not _confirmed(confirm):
        return
    physics_remote.with_options(gpu=gpu, timeout=int(minutes * 120)).remote(shlex.split(args))


@app.local_entrypoint()
def finetune(args: str = "", gpu: str = "L4", minutes: float = 25, confirm: bool = False) -> None:
    """finetune.py's flags in `args`, paths on the Volume: --from /vol/runs/gnn-2/checkpoints/10000.safetensors --data
    /vol/data/piles-1 --run /vol/runs/<run> (--worlds defaults to /vol/worlds/piles-1). `minutes`: what the estimate
    assumes (rest-a's recipe, 6,000 steps at about 0.15 s and 5 minutes of start: 20); the container is stopped at
    twice that, so a slow run costs at most twice the estimate. Run it with `modal run --detach`."""
    import shlex
    argv = shlex.split(args)
    steps = int(argv[argv.index("--steps") + 1]) if "--steps" in argv else 10_000
    _estimate(f"finetune {steps} steps ({minutes:.0f} min)", minutes / 60, gpu)
    needed = steps * 0.15 / 60 + 5
    if needed > minutes:
        print(f"note: {steps} steps at 0.15 s and 5 minutes of start is about {needed:.0f} minutes, over {minutes:.0f}")
    if not _confirmed(confirm):
        return
    finetune_remote.with_options(gpu=gpu, timeout=int(minutes * 120)).remote(argv)


@app.local_entrypoint()
def suite(weights: str, sets: str = "usual,far", run: str = "", nudges: int = 0, shard_piles: int = 0,
          minutes: float = 30, confirm: bool = False) -> None:
    """The explosion suite on L4s: `weights` a weights file on the Volume (e.g. /vol/runs/cloud-rest-a/checkpoints/
    6000.safetensors), `sets` a comma list of usual, far, mixed, heldOut, big, blasts; with usual, the rest test too.
    Worlds are read from /vol/worlds (piles-1/ and suite/), results go to /vol/suites/<run> (run: a time stamp unless
    given). `nudges`: rollouts a pile (0: each set's: usual and far 4, the rest 1); `shard_piles`: piles a shard (0: about
    ten minutes of work, at most 16 shards a set). `minutes`: what the estimate assumes of a shard; a container is
    stopped at twice that. Shards run in parallel, at most 16 containers. Fetch with the command printed at the end,
    then `python Tools/neuralphysics/report.py <folder>`."""
    import json
    import sys
    sys.path.insert(0, str(HERE))
    import suite as suite_lib   # (standard library only, here: this environment has no numpy, torch or warp)
    names = [s for s in sets.split(",") if s]
    for name in names:
        if name not in suite_lib.SETS:
            raise SystemExit(f"unknown set {name!r}: {', '.join(suite_lib.SETS)}")
    run = run or time.strftime("suite-%Y%m%d-%H%M")
    out = f"{VOL}/suites/{run}"
    data = Path("~/MetalRendererNeuralPhysics/datasets/piles-1").expanduser()
    bodies = {e["seed"]: e["bodies"] for e in json.loads((data / "index.json").read_text())["episodes"]}
    specs, seconds = [], 0.0
    for name in names:
        # (Where each file is, from the local mirror of /vol/worlds: the test piles at its top, train/val in piles-1/.)
        local = Path("~/MetalRendererNeuralPhysics/worlds").expanduser()
        ps = [(s, f"{VOL}/worlds/{Path(p).relative_to(local)}") for s, p in suite_lib.piles(name, local, data)]
        mean = (sum(bodies[s] for s, _ in ps) / max(len(ps), 1)) if name in ("usual", "far") \
            else suite_lib.MEAN_BODIES[name]
        k = nudges or suite_lib.SETS[name].nudges
        per = shard_piles or suite_lib.plan_shard_piles(name, len(ps), mean, nudges or None)
        made = suite_lib.shards(name, ps, per, nudges or None, weights=weights, out=out)
        truth, net = suite_lib.body_steps(name, len(ps), mean, nudges or None)
        print(f"{name}: {len(ps)} piles x {k} rollouts of about {mean:.0f} bodies, {len(made)} shards of up to {per} piles; "
              f"{truth / 1e6:.0f} M truth and {net / 1e6:.0f} M network body-steps")
        specs += made
        seconds += truth / suite_lib.TRUTH_RATE + net / suite_lib.NETWORK_RATE
    if "usual" in names:
        specs.append({"set": "rest", "weights": weights, "data": f"{VOL}/data/piles-1", "worlds": f"{VOL}/worlds",
                      "out": out})
        seconds += 180
    containers = min(16, len(specs))
    seconds += 120 * len(specs)   # (a container's start: image, the Volume, the kernels' compile or load)
    note = f"suite {run} ({len(specs)} shards, assuming 1.7 M truth and 1.0 M network body-steps/s)"
    _estimate(note, seconds / containers / 3600, "L4", containers=containers)
    if not _confirmed(confirm):
        return
    failed = 0
    for r in suite_remote.with_options(timeout=int(minutes * 120)).map(specs, order_outputs=False,
                                                                       return_exceptions=True):
        if isinstance(r, Exception):
            failed += 1
            print(f"failed: {r!r}")
        else:
            print(json.dumps(r))
    dest = f"~/MetalRendererNeuralPhysics/suites/{run}"
    print(f"{'' if not failed else f'{failed} shards failed; '}fetch: modal volume get --force neural-physics "
          f"/suites/{run} {dest}  then  python Tools/neuralphysics/report.py {dest}")


@app.local_entrypoint()
def evaluate(args: str = "", gpu: str = "L4", confirm: bool = False) -> None:
    """Not yet (P0 step 3). `args` will be evaluate.py's flags."""
    print("evaluate: not yet (P0 step 3)")


@app.local_entrypoint()
def fetch(run: str, to: str = "~/MetalRendererNeuralPhysics/runs") -> None:
    """A run's whole folder into `to/<run>-cloud`, through `modal volume get`. Free."""
    dest = Path(to).expanduser() / f"{run}-cloud"
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["modal", "volume", "get", "--force", "neural-physics", f"/runs/{run}", str(dest)], check=True)
    print(f"{run} into {dest}")
