"""Phase P on Modal: references, training and evaluation of the neural renderer on NVIDIA GPUs.

Everything paid prints an estimate first and runs only with --confirm. Data, checkpoints and reports live on the
Volume `neural-rendering`: /vol/data/<name>/<set>/shard-*.safetensors and /vol/runs/<run>/.

    modal run Tools/neuralrender/modal_app.py::smoke
    modal run Tools/neuralrender/modal_app.py::convergence --count 32 --spps 256,1024,4096,16384 [--confirm]
    modal run Tools/neuralrender/modal_app.py::render --name pilot --set usual --shards 0:8 --spp 1024 [--confirm]
    modal run --detach Tools/neuralrender/modal_app.py::train --args "--data pilot --run first" [--gpu H100] [--confirm]
    modal run Tools/neuralrender/modal_app.py::evaluate --args "--data pilot --run first --bench" [--confirm]
    modal run Tools/neuralrender/modal_app.py::fetch --run first
"""
from __future__ import annotations

import shlex
import sys
import time
from pathlib import Path

import modal

HERE = Path(__file__).resolve().parent
VOL = "/vol"
CODE = "/root/nr"

# Modal's list prices, $ per hour (modal.com/pricing, read 2026-11-29). CPU per physical core, memory per GiB.
PRICE = {"L4": 0.80, "A10": 1.10, "L40S": 1.95, "A100-40GB": 2.10, "A100-80GB": 2.50, "H100": 3.95, "H200": 4.54,
         "B200": 6.25, "cpu-core": 0.0472, "mem-gib": 0.0080}

app = modal.App("neural-rendering")
volume = modal.Volume.from_name("neural-rendering", create_if_missing=True)
image = (
    modal.Image.debian_slim(python_version="3.11")
    .uv_pip_install(requirements=[str(HERE / "requirements.txt")])
    .env({"PYTHONDONTWRITEBYTECODE": "1", "PYTHONUNBUFFERED": "1"})
    .add_local_dir(HERE, CODE, ignore=["tests", "**/__pycache__", ".pytest_cache", "*.md", ".gitignore"])
)


def _code() -> None:
    if CODE not in sys.path:
        sys.path.insert(0, CODE)


def _variant(preferred: str) -> str:
    """Set Mitsuba's variant: `preferred`, else the LLVM one; says which."""
    import mitsuba as mi
    for v in (preferred, "llvm_ad_rgb"):
        try:
            mi.set_variant(v)
            print(f"mitsuba variant {v}")
            return v
        except Exception as e:  # noqa: BLE001 (a variant that can't load raises various errors)
            print(f"mitsuba variant {v} unavailable: {e}")
    raise RuntimeError("no Mitsuba variant loads")


# ---------------------------------------------------------------- remote functions

@app.function(image=image, gpu="L4", timeout=900)
def smoke_remote() -> dict:
    """Mitsuba's CUDA variant and torch on the GPU: one reference, one forward and backward of the default model."""
    _code()
    import numpy as np
    import torch

    import model as model_lib
    import render_mitsuba
    import rooms
    import tokens

    out: dict = {"cuda": torch.cuda.is_available(), "gpu": torch.cuda.get_device_name(0)}
    out["variant"] = _variant("cuda_ad_rgb")
    spec = rooms.generate(0)
    for spp in (16, 256, 1024):
        t0 = time.time()
        img, bad = render_mitsuba.render(spec, 0, spp)
        out[f"render_{spp}spp_s"] = round(time.time() - t0, 3)
    out["image_mean"], out["nonfinite"] = float(img.mean()), bad

    m = model_lib.RayTransformer().cuda()
    t, k = tokens.encode(spec, 0)
    tt = torch.from_numpy(np.repeat(t[None], 16, 0)).cuda()
    kk = torch.from_numpy(np.repeat(k[None], 16, 0)).cuda()
    rr = torch.nn.functional.normalize(torch.randn(16, 4096, 3, device="cuda"), dim=-1)
    opt = torch.optim.AdamW(m.parameters())
    for i in range(13):                      # 3 warm-ups, then 10 timed training steps
        if i == 3:
            torch.cuda.synchronize()
            t0 = time.time()
        with torch.autocast("cuda", dtype=torch.bfloat16):
            loss = m(tt, kk, rr).float().abs().mean()
        opt.zero_grad()
        loss.backward()
        opt.step()
    torch.cuda.synchronize()
    out["train_steps_per_s_b16_r4096"] = round(10 / (time.time() - t0), 2)
    return out


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=1800, retries=2)
def render_shard(name: str, set: str, index: int, spp: int, variant: str = "cuda_ad_rgb") -> str:
    _code()
    import render_mitsuba
    _variant(variant)
    path = render_mitsuba.build_shard(set, index, spp, root=f"{VOL}/data", name=name)
    volume.commit()
    return str(path)


@app.function(image=image, gpu="L4", timeout=3600)
def convergence_remote(count: int, spps: list[int], variant: str = "cuda_ad_rgb") -> list[dict]:
    """`count` validation samples of `usual` at each spp; display PSNR of each against the highest spp."""
    _code()
    import display
    import render_mitsuba
    import rooms
    _variant(variant)
    rows = []
    seeds = [s for s in range(100000) if rooms.split(s) == "val"][:(count + 3) // 4]
    for seed in seeds:
        spec = rooms.generate(seed)
        for v in range(4):
            if len(rows) == count:
                break
            imgs, secs = {}, {}
            for spp in sorted(spps):
                t0 = time.time()
                imgs[spp], _ = render_mitsuba.render(spec, v, spp)
                secs[spp] = time.time() - t0
            ref = display.to_display(imgs[max(spps)])
            rows.append({"seed": seed, "view": v,
                         "psnr": {spp: float(display.psnr(display.to_display(imgs[spp]), ref)) for spp in spps
                                  if spp != max(spps)},
                         "seconds": {k: float(s) for k, s in secs.items()}})
    return rows   # plain Python values only: the local client has no numpy to unpickle with


@app.function(image=image, gpu="A100-80GB", volumes={VOL: volume}, timeout=12 * 3600, memory=65536)
def train_remote(argv: list[str]) -> None:
    _code()
    import train
    volume.reload()
    train.main(["--root", VOL, *argv], on_checkpoint=volume.commit)
    volume.commit()


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=2 * 3600, memory=32768)
def evaluate_remote(argv: list[str]) -> None:
    _code()
    import evaluate
    volume.reload()
    evaluate.main(["--root", VOL, *argv])
    volume.commit()


# ---------------------------------------------------------------- local entrypoints

def _estimate(what: str, hours: float, gpu: str, containers: int = 1) -> float:
    cost = hours * PRICE[gpu]
    print(f"{what}: about {hours:.2f} GPU-hours on {gpu} ({containers} container(s)), about ${cost:.2f} "
          f"at ${PRICE[gpu]:.2f}/h")
    return cost


def _confirmed(confirm: bool) -> bool:
    if not confirm:
        print("estimate only: run again with --confirm to start it")
    return confirm


@app.local_entrypoint()
def smoke() -> None:
    """One L4 for about a minute (the image builds first, unbilled)."""
    for k, v in smoke_remote.remote().items():
        print(f"{k}: {v}")


@app.local_entrypoint()
def convergence(count: int = 32, spps: str = "256,1024,4096,16384", sec_per_kspp: float = 0.3,
                confirm: bool = False) -> None:
    levels = [int(s) for s in spps.split(",")]
    _estimate("convergence", count * sum(levels) / 1000 * sec_per_kspp / 3600 + 0.05, "L4")
    if not _confirmed(confirm):
        return
    rows = convergence_remote.remote(count, levels)
    top = max(levels)
    for spp in sorted(levels)[:-1]:
        ps = [r["psnr"][spp] for r in rows]
        secs = sum(r["seconds"][spp] for r in rows) / len(rows)
        print(f"{spp:>6} spp vs {top}: mean {sum(ps) / len(ps):.2f} dB, min {min(ps):.2f} dB, {secs:.2f} s/sample")


@app.local_entrypoint()
def render(name: str, set: str = "usual", shards: str = "0:1", spp: int = 1024, sec_per_sample: float = 0.5,
           variant: str = "cuda_ad_rgb", confirm: bool = False) -> None:
    a, b = (int(x) for x in shards.split(":"))
    n = b - a
    _estimate(f"render {n} shard(s) of {name}/{set} at {spp} spp", n * 256 * sec_per_sample / 3600 + n * 0.02,
              "L4", n)
    if not _confirmed(confirm):
        return
    t0 = time.time()
    for path in render_shard.starmap([(name, set, i, spp, variant) for i in range(a, b)]):
        print(path, f"({time.time() - t0:.0f} s)")


@app.local_entrypoint()
def train(args: str, gpu: str = "A100-80GB", steps: int = 100000, steps_per_s: float = 10.0,
          confirm: bool = False) -> None:
    """`args` are train.py's flags without --root; --steps is taken from here."""
    _estimate(f"train {steps} steps", steps / steps_per_s / 3600, gpu)
    if not _confirmed(confirm):
        return
    train_remote.with_options(gpu=gpu).remote([*shlex.split(args), "--steps", str(steps)])


@app.local_entrypoint()
def evaluate(args: str, minutes: float = 15.0, confirm: bool = False) -> None:
    """`args` are evaluate.py's flags without --root."""
    _estimate("evaluate", minutes / 60, "L4")
    if not _confirmed(confirm):
        return
    evaluate_remote.remote(shlex.split(args))


@app.local_entrypoint()
def fetch(run: str, to: str = "~/MetalRendererNeuralRendering/runs") -> None:
    """A run's reports, logs, configs and grids (not its checkpoints) into `to/<run>/`. Free."""
    dest = Path(to).expanduser() / run
    count = 0
    for entry in volume.listdir(f"runs/{run}", recursive=True):
        if entry.type != modal.volume.FileEntryType.FILE or not entry.path.endswith((".md", ".json", ".jsonl", ".png")):
            continue
        local = dest / Path(entry.path).relative_to(f"runs/{run}")
        local.parent.mkdir(parents=True, exist_ok=True)
        with open(local, "wb") as f:
            for chunk in volume.read_file(entry.path):
                f.write(chunk)
        count += 1
    print(f"{count} files into {dest}")
