"""Phase P on Modal: references, training and evaluation of the neural renderer on NVIDIA GPUs.

Everything paid prints an estimate first and runs only with --confirm. Data, checkpoints and reports live on the
Volume `neural-rendering`: /vol/data/<name>/<set>/shard-*.safetensors and /vol/runs/<run>/.

    modal run Tools/neuralrender/modal_app.py::smoke
    modal run Tools/neuralrender/modal_app.py::convergence --count 32 --spps 256,1024,4096,16384 [--confirm]
    modal run Tools/neuralrender/modal_app.py::render --name full --set usual --shards 0:160 [--spp 4096] [--confirm]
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


# References render on L40S: 0.41 s a 4096-spp sample against the L4's 1.13 and the A10's 1.21 (2026-11-30), so
# $8.85 per 40k samples against $10.00 and $14.81, and 2.75x sooner. The path tracing is the whole cost (RT cores).
RENDER_GPU = "L40S"
RENDER_S_PER_KSPP = {"L40S": 0.41 / 4.096, "L4": 1.125 / 4.096, "A10": 1.21 / 4.096}


@app.function(image=image, gpu=RENDER_GPU, volumes={VOL: volume}, timeout=3 * 3600, retries=2)
def render_shards(name: str, set: str, indices: list[int], spp: int, variant: str = "cuda_ad_rgb") -> list[str]:
    """A run of shards in one container, so its start (image, Mitsuba import, JIT warm-up) is paid once for all of
    them. Each shard is committed as it lands, so a retry or a resume skips the finished ones."""
    _code()
    import render_mitsuba
    _variant(variant)
    paths = []
    for index in indices:
        paths.append(str(render_mitsuba.build_shard(set, index, spp, root=f"{VOL}/data", name=name)))
        volume.commit()
    return paths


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


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=3600, memory=32768)
def bench_remote(data_name: str, spp_list: list[int], rooms_n: int, steps: int) -> dict:
    """A/B of the old and new paths on one L4, alternating: references per view vs per room; training steps with the
    batches sampled on the CPU (workers) vs on the device, eager vs compiled; predict one image vs 8 at a time."""
    _code()
    import numpy as np
    import torch

    import data
    import evaluate
    import model as model_lib
    import render_mitsuba as rm
    import rooms
    out: dict = {}

    _variant("cuda_ad_rgb")
    rm.render(rooms.generate(10_000), 0, 16)            # JIT warm-up outside the timings
    for spp in spp_list:
        specs = [rooms.generate(10_001 + k) for k in range(rooms_n)]
        times = {"view": 0.0, "room": 0.0}
        for rnd in range(2):                              # two alternating rounds
            for how in (("view", "room") if rnd == 0 else ("room", "view")):
                t0 = time.time()
                for spec in specs:
                    if how == "view":
                        for v in range(len(spec.views)):
                            rm.render(spec, v, spp)
                    else:
                        rm.render_room(spec, spp)
                times[how] += time.time() - t0
        n = 2 * rooms_n * 4
        out[f"render_{spp}spp_s_per_sample"] = {k: round(t / n, 4) for k, t in times.items()}

    torch.backends.cuda.matmul.allow_tf32 = True
    samples = data.Samples.load(VOL, data_name, "usual", max_shards=2, split="train")
    out["train_samples"] = len(samples)
    dev = "cuda"
    on = data.DeviceSamples(samples, dev)

    def time_steps(device_data: bool, compiled: bool, fused: bool) -> float:
        torch.manual_seed(0)
        m = model_lib.RayTransformer().to(dev)
        opt = torch.optim.AdamW(m.parameters(), lr=1e-4, fused=fused)
        fwd = torch.compile(m) if compiled else m
        if device_data:
            gen = torch.Generator(device=dev).manual_seed(0)
            nb = lambda: data.sample_batch_device(on, gen, 16, 4096)
        else:
            it = iter(torch.utils.data.DataLoader(data.BatchStream(samples, 16, 4096), batch_size=None,
                                                  num_workers=4))
            nb = lambda: {k: v.to(dev, non_blocking=True) for k, v in next(it).items()}

        def step():
            b = nb()
            with torch.autocast(dev, dtype=torch.bfloat16):
                o = fwd(b["tokens"], b["mask"], b["rays"]).float()
            loss = torch.nn.functional.l1_loss(o, torch.log1p(b["target"]))
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()

        for _ in range(20):                               # warm-up (and compilation)
            step()
        torch.cuda.synchronize()
        t0 = time.time()
        for _ in range(steps):
            step()
        torch.cuda.synchronize()
        return round(steps / (time.time() - t0), 2)

    configs = {"host_eager": (False, False, False), "device_eager_fused": (True, False, True),
               "device_compiled_fused": (True, True, True)}
    res = {k: [] for k in configs}
    for rnd in range(2):
        for k in (list(configs) if rnd == 0 else list(reversed(configs))):
            res[k].append(time_steps(*configs[k]))
    out["train_steps_per_s"] = res

    rng = np.random.default_rng(0)
    gen = torch.Generator(device=dev).manual_seed(0)
    for name, fn in (("host", lambda: data.sample_batch(samples, rng, 16, 4096)),
                     ("device", lambda: data.sample_batch_device(on, gen, 16, 4096))):
        fn()
        torch.cuda.synchronize()
        t0 = time.time()
        for _ in range(50):
            fn()
        torch.cuda.synchronize()
        out[f"batch_sampling_ms_{name}"] = round((time.time() - t0) / 50 * 1000, 2)

    m = model_lib.RayTransformer().to(dev)
    tk, mk = samples.tokens[:16], samples.mask[:16]
    for name, kw in (("one_at_a_time", dict(rays_per_call=16384, group=1)), ("grouped_8", dict(group=8))):
        evaluate.predict(m, tk[:2], mk[:2], samples.height, samples.width, dev, **kw)
        torch.cuda.synchronize()
        t0 = time.time()
        evaluate.predict(m, tk, mk, samples.height, samples.width, dev, **kw)
        torch.cuda.synchronize()
        out[f"predict_ms_per_image_{name}"] = round((time.time() - t0) / 16 * 1000, 1)
    return out


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=1800, memory=32768)
def profile_remote(data_name: str, steps: int) -> dict:
    """The compiled training step: SDPA vs matmul attention (alternating), then a torch.profiler table of the
    faster one's CUDA kernels."""
    _code()
    import torch
    from torch.profiler import ProfilerActivity, profile

    import data
    import model as model_lib
    torch.backends.cuda.matmul.allow_tf32 = True
    dev = "cuda"
    on = data.DeviceSamples(data.Samples.load(VOL, data_name, "usual", max_shards=2, split="train"), dev)
    out: dict = {}

    def build(attention: str):
        model_lib.ATTENTION = attention
        torch.manual_seed(0)
        m = model_lib.RayTransformer().to(dev)
        opt = torch.optim.AdamW(m.parameters(), lr=1e-4, fused=True)
        fwd = torch.compile(m)
        gen = torch.Generator(device=dev).manual_seed(0)

        def step():
            b = data.sample_batch_device(on, gen, 16, 4096)
            with torch.autocast(dev, dtype=torch.bfloat16):
                o = fwd(b["tokens"], b["mask"], b["rays"]).float()
            loss = torch.nn.functional.l1_loss(o, torch.log1p(b["target"]))
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()
        for _ in range(20):
            step()
        torch.cuda.synchronize()
        return step

    def rate(step) -> float:
        torch.cuda.synchronize()
        t0 = time.time()
        for _ in range(steps):
            step()
        torch.cuda.synchronize()
        return round(steps / (time.time() - t0), 2)

    res = {"sdpa": [], "matmul": []}
    for rnd in range(2):
        for att in (("sdpa", "matmul") if rnd == 0 else ("matmul", "sdpa")):
            torch._dynamo.reset()
            res[att].append(rate(build(att)))
    out["compiled_steps_per_s"] = res
    best = max(res, key=lambda k: sum(res[k]))
    torch._dynamo.reset()
    step = build(best)
    with profile(activities=[ProfilerActivity.CUDA]) as prof:
        for _ in range(10):
            step()
        torch.cuda.synchronize()
    out["profile_of"] = best
    out["kernels"] = prof.key_averages().table(sort_by="self_cuda_time_total", row_limit=18, max_name_column_width=70)
    return out


@app.function(image=image, gpu="L4", volumes={VOL: volume}, timeout=3600, memory=32768)
def compile_modes_remote(data_name: str, steps: int, modes: list[str]) -> dict:
    """Training steps/s of the compiled step under each torch.compile mode (compile time apart)."""
    _code()
    import torch

    import data
    import model as model_lib
    torch.backends.cuda.matmul.allow_tf32 = True
    dev = "cuda"
    on = data.DeviceSamples(data.Samples.load(VOL, data_name, "usual", max_shards=2, split="train"), dev)
    out = {}
    for mode in modes:
        torch._dynamo.reset()
        torch.manual_seed(0)
        m = model_lib.RayTransformer().to(dev)
        opt = torch.optim.AdamW(m.parameters(), lr=1e-4, fused=True)
        fwd = torch.compile(m) if mode == "default" else torch.compile(m, mode=mode)
        gen = torch.Generator(device=dev).manual_seed(0)

        def step():
            b = data.sample_batch_device(on, gen, 16, 4096)
            with torch.autocast(dev, dtype=torch.bfloat16):
                o = fwd(b["tokens"], b["mask"], b["rays"]).float()
            loss = torch.nn.functional.l1_loss(o, torch.log1p(b["target"]))
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()
        t0 = time.time()
        for _ in range(20):
            step()
        torch.cuda.synchronize()
        compile_s = time.time() - t0
        t0 = time.time()
        for _ in range(steps):
            step()
        torch.cuda.synchronize()
        out[mode] = {"steps_per_s": round(steps / (time.time() - t0), 2), "compile_s": round(compile_s, 1)}
    return out


@app.function(image=image, gpu="L4", timeout=1800)
def render_rate_remote(spp: int, rooms_n: int) -> dict:
    """Seconds per reference (per-room path) on whatever GPU this runs on (`with_options(gpu=...)`)."""
    _code()
    import torch

    import render_mitsuba as rm
    import rooms
    _variant("cuda_ad_rgb")
    rm.render(rooms.generate(10_000), 0, 16)
    t0 = time.time()
    for k in range(rooms_n):
        rm.render_room(rooms.generate(10_001 + k), spp)
    return {"gpu": torch.cuda.get_device_name(0), "s_per_sample": round((time.time() - t0) / (rooms_n * 4), 4)}


@app.function(image=image, gpu="A100-80GB", volumes={VOL: volume}, timeout=12 * 3600, memory=65536)
def train_remote(argv: list[str]) -> None:
    _code()
    import train
    volume.reload()
    train.main(["--root", VOL, *argv], on_checkpoint=volume.commit)
    volume.commit()


@app.function(image=image, gpu="A100-80GB", volumes={VOL: volume}, timeout=4 * 3600, memory=65536)
def train_eval_remote(argv: list[str], eval_argv: list[str]) -> dict:
    """Train, then evaluate the last checkpoint on the same GPU; returns each set's summary rows (plain floats).
    A preempted container restarts with the same input and resumes from `last.pt`."""
    _code()
    import json
    import evaluate
    import train
    volume.reload()
    train.main(["--root", VOL, *argv], on_checkpoint=volume.commit)
    volume.commit()
    evaluate.main(["--root", VOL, *eval_argv])
    volume.commit()
    run = argv[argv.index("--run") + 1]
    latest = max((Path(VOL) / "runs" / run).glob("eval-*/eval.json"), key=lambda q: int(q.parent.name[5:]))
    sets = json.loads(latest.read_text())["sets"]
    return {name: v["summary"] for name, v in sets.items()}


# P6.6 (size) and P6.7 (sharpness): name -> (train.py flags, speed relative to the default model). Short runs of the
# same steps and schedule; `s-base` is their control.
SCREEN = {
    "s-base": ("", 1.0),
    "s-w384": ("--width 384", 0.5),
    "s-dec2": ("--dec 2", 1.4),
    "s-dec6": ("--dec 6", 0.75),
    "s-f16": ("--freqs 16", 1.0),
    "s-r2k": ("--rays 2048", 1.8),
    "s-r8k": ("--rays 8192", 0.5),
    "s-d2.5k": ("--max-shards 40", 1.0),
    "s-d5k": ("--max-shards 80", 1.0),
    "x-geom": ("--geometry-bias box", 0.7),
    "x-geom2": ("--geometry-bias", 0.65),
    "x-geom2-w384-dec2": ("--geometry-bias --width 384 --dec 2", 0.8),
    "x-hit": ("--geometry-bias --hit-features 1 --width 384 --dec 2", 0.9),
    "x-mirror": ("--geometry-bias --hit-features 2 --detail-frac 0.25 --width 384 --dec 2", 0.8),
    "x-refine": ("--refiner 32", 0.9),
}
SCREEN_OVERHEAD_MIN = 7.0    # load, compile, validations, evaluation on the A100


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
def render(name: str, set: str = "usual", shards: str = "0:1", spp: int = 4096, gpu: str = RENDER_GPU,
           per_container: int = 8, variant: str = "cuda_ad_rgb", confirm: bool = False) -> None:
    a, b = (int(x) for x in shards.split(":"))
    n = b - a
    runs = [list(range(i, min(i + per_container, b))) for i in range(a, b, per_container)]
    per_sample = RENDER_S_PER_KSPP[gpu] * spp / 1000 + 0.02          # + the per-room scene build
    _estimate(f"render {n} shard(s) of {name}/{set} at {spp} spp", (n * 256 * per_sample + len(runs) * 60) / 3600,
              gpu, len(runs))
    if not _confirmed(confirm):
        return
    t0 = time.time()
    fn = render_shards if gpu == RENDER_GPU else render_shards.with_options(gpu=gpu)
    for paths in fn.starmap([(name, set, run, spp, variant) for run in runs]):
        print(f"{len(paths)} shards, last {paths[-1]} ({time.time() - t0:.0f} s)")


@app.local_entrypoint()
def train(args: str, gpu: str = "A100-80GB", steps: int = 100000, steps_per_s: float = 10.0,
          confirm: bool = False) -> None:
    """`args` are train.py's flags without --root; --steps is taken from here."""
    _estimate(f"train {steps} steps", steps / steps_per_s / 3600, gpu)
    if not _confirmed(confirm):
        return
    train_remote.with_options(gpu=gpu).remote([*shlex.split(args), "--steps", str(steps)])


@app.local_entrypoint()
def screen(data: str = "full", runs: str = "", steps: int = 20000, steps_per_s: float = 59.0,
           confirm: bool = False) -> None:
    """The SCREEN runs (all, or the comma-separated `runs`), each on its own A100-80GB in parallel, each evaluated
    on the test sets; prints a table of test PSNR/SSIM per set."""
    names = [n for n in (runs.split(",") if runs else SCREEN) if n]
    hours = sum(steps / (steps_per_s * SCREEN[n][1]) / 3600 + SCREEN_OVERHEAD_MIN / 60 for n in names)
    _estimate(f"screen {len(names)} runs of {steps} steps", hours, "A100-80GB", len(names))
    if not _confirmed(confirm):
        return
    calls = [([*shlex.split(SCREEN[n][0]), "--data", data, "--run", n, "--steps", str(steps), "--warmup", "1000"],
              ["--data", data, "--run", n, "--grids", "8", "--floor-count", "256"]) for n in names]
    t0 = time.time()
    print("| run | usual | crowded | lights | usual highlight | usual edge |\n|---|---|---|---|---|---|")
    for n, summary in zip(names, train_eval_remote.starmap(calls, order_outputs=True)):
        cells = []
        for set in ("usual", "crowded", "lights"):
            row = next((r for r in summary.get(set, []) if r["bin"] == "all"), None)
            cells.append(f"{row['net_psnr']:.2f} / {row['net_ssim']:.3f}" if row else "-")
        row = next((r for r in summary.get("usual", []) if r["bin"] == "all"), {})
        cells += [f"{row[k]:.2f}" if k in row else "-" for k in ("highlight_psnr", "edge_psnr")]
        print(f"| {n} | {' | '.join(cells)} |  ({time.time() - t0:.0f} s)", flush=True)


@app.local_entrypoint()
def evaluate(args: str, minutes: float = 15.0, confirm: bool = False) -> None:
    """`args` are evaluate.py's flags without --root."""
    _estimate("evaluate", minutes / 60, "L4")
    if not _confirmed(confirm):
        return
    evaluate_remote.remote(shlex.split(args))


@app.local_entrypoint()
def bench(data: str = "pilot1k", spps: str = "1024,4096", rooms_n: int = 3, steps: int = 200,
          confirm: bool = False) -> None:
    """The old-vs-new A/B (bench_remote) on one L4."""
    _estimate("bench", 0.2, "L4")
    if not _confirmed(confirm):
        return
    for k, v in bench_remote.remote(data, [int(s) for s in spps.split(",")], rooms_n, steps).items():
        print(f"{k}: {v}")


@app.local_entrypoint()
def profile(data: str = "pilot1k", steps: int = 200, confirm: bool = False) -> None:
    """The compiled training step's attention A/B and kernel profile (profile_remote) on one L4."""
    _estimate("profile", 0.1, "L4")
    if not _confirmed(confirm):
        return
    out = profile_remote.remote(data, steps)
    print("compiled steps/s:", out["compiled_steps_per_s"])
    print(f"kernels of the {out['profile_of']} step (10 steps):")
    print(out["kernels"])


@app.local_entrypoint()
def costs(data: str = "pilot1k", steps: int = 200, spp: int = 4096, rooms_n: int = 3,
          gpus: str = "L4,A10,L40S", modes: str = "default,max-autotune-no-cudagraphs,max-autotune",
          confirm: bool = False) -> None:
    """Which compile mode trains fastest, and which GPU renders a reference cheapest."""
    _estimate("costs", 0.25, "L4")
    if not _confirmed(confirm):
        return
    calls = {g: render_rate_remote.with_options(gpu=g).spawn(spp, rooms_n) for g in gpus.split(",")}
    print("compile modes:", compile_modes_remote.remote(data, steps, modes.split(",")))
    for g, call in calls.items():
        r = call.get()
        print(f"{g}: {r['gpu']}, {r['s_per_sample']} s/sample at {spp} spp, "
              f"${r['s_per_sample'] * PRICE[g] / 3600 * 40000:.2f} per 40k samples")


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
