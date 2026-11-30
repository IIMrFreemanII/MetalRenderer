"""Training of the RayTransformer: `python train.py --root R --data NAME --run RUN` (see the plan, "Training")."""
from __future__ import annotations

import argparse
import json
import math
import sys
import time
from pathlib import Path

import numpy as np
import torch

import data
import display
import evaluate
import model as model_lib


def torch_display(x: torch.Tensor) -> torch.Tensor:
    """display.to_display in torch: clamp to [0, 1], then the sRGB curve (the pow on clamp(min=1e-6))."""
    x = x.clamp(0.0, 1.0)
    return torch.where(x <= 0.0031308, 12.92 * x, 1.055 * torch.pow(x.clamp(min=1e-6), 1.0 / 2.4) - 0.055)


def learning_rate(step: int, a) -> float:
    if step < a.warmup:
        return a.lr * (step + 1) / a.warmup
    t = min(1.0, (step - a.warmup) / max(1, a.steps - a.warmup))
    return a.lr_end + 0.5 * (a.lr - a.lr_end) * (1.0 + math.cos(math.pi * t))


def parse(argv) -> argparse.Namespace:
    p = argparse.ArgumentParser()
    p.add_argument("--root", required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--set", default="usual")
    p.add_argument("--steps", type=int, default=100000)
    p.add_argument("--batch", type=int, default=16)
    p.add_argument("--rays", type=int, default=4096)
    p.add_argument("--width", type=int, default=256)
    p.add_argument("--heads", type=int, default=8)
    p.add_argument("--enc", type=int, default=6)
    p.add_argument("--dec", type=int, default=4)
    p.add_argument("--freqs", type=int, default=10)
    p.add_argument("--geometry-bias", nargs="?", const="exact", choices=("exact", "box"), default=None,
                   help="ray-token geometry bias in the decoder's attention: exact shapes (the default) or boxes")
    p.add_argument("--hit-features", type=int, nargs="?", const=2, default=0, choices=(0, 1, 2),
                   help="first hit, normal, mirror direction and light visibility from the tokens (needs "
                        "--geometry-bias); 2, the default, also traces the mirror ray")
    p.add_argument("--detail-frac", type=float, default=0.0,
                   help="share of each image's rays drawn from its highlight and edge pixels, importance-weighted")
    p.add_argument("--refiner", type=int, default=0, help="channels of a CNN refiner over the decoded image (0: none)")
    p.add_argument("--patch", type=int, default=None,
                   help="train on square patches of rays of this size (default 16 with a refiner, else 0)")
    p.add_argument("--lr", type=float, default=3e-4)
    p.add_argument("--lr-end", type=float, default=1e-5)
    p.add_argument("--warmup", type=int, default=2000)
    p.add_argument("--wd", type=float, default=0.01)
    p.add_argument("--clip", type=float, default=1.0)
    p.add_argument("--display-weight", type=float, default=0.0)
    p.add_argument("--no-jitter", action="store_true")
    p.add_argument("--val-every", type=int, default=2000)
    p.add_argument("--val-count", type=int, default=64)
    p.add_argument("--checkpoint-every", type=int, default=5000)
    p.add_argument("--log-every", type=int, default=100)
    p.add_argument("--init", default=None)
    p.add_argument("--overfit", type=int, default=0)
    p.add_argument("--device", default="auto")
    p.add_argument("--workers", type=int, default=-1)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--no-bf16", action="store_true")
    p.add_argument("--max-shards", type=int, default=None)
    p.add_argument("--host-data", action="store_true",
                   help="sample batches on the CPU (workers) instead of from the data on the device")
    p.add_argument("--no-compile", action="store_true", help="eager PyTorch even on CUDA")
    p.add_argument("--compile-mode", default="default",
                   help="torch.compile mode: default, max-autotune-no-cudagraphs or max-autotune")
    return p.parse_args(argv)


def validate(model, val: data.Samples, device: str) -> tuple[float, float]:
    """Mean display PSNR and SSIM of the full images of `val`."""
    pred = evaluate.predict(model, val.tokens, val.mask, val.height, val.width, device)
    psnr, ssim = [], []
    for n in range(len(val)):
        ref, net = display.to_display(val.image[n]), display.to_display(pred[n])
        psnr.append(min(display.psnr(net, ref), 100.0))
        ssim.append(display.ssim(net, ref))
    return float(np.mean(psnr)), float(np.mean(ssim))


def main(argv=None, on_checkpoint=None) -> None:
    """Train. `on_checkpoint()` (no arguments) is called after each checkpoint is written (Modal commits its volume)."""
    a = parse(argv)
    if a.patch is None:
        a.patch = 16 if a.refiner else 0
    device = evaluate.pick_device(a.device)
    workers = a.workers if a.workers >= 0 else (4 if device == "cuda" else 0)
    use_bf16 = device == "cuda" and not a.no_bf16
    on_device = (device in ("cuda", "mps") or a.patch > 0 or a.detail_frac > 0) and not a.host_data   # the device sampler
    if device == "cuda":
        torch.backends.cuda.matmul.allow_tf32 = True
        torch.backends.cudnn.allow_tf32 = True
    run_dir = Path(a.root) / "runs" / a.run
    run_dir.mkdir(parents=True, exist_ok=True)
    torch.manual_seed(a.seed)

    train = data.Samples.load(a.root, a.data, a.set, a.max_shards, split="train" if a.set == "usual" else None)
    val = data.Samples.load(a.root, a.data, a.set, a.max_shards, split="val" if a.set == "usual" else None)
    if a.overfit:
        train = train.first(a.overfit)
        val = train
    else:
        val = val.first(a.val_count)
    if len(train) == 0:
        raise SystemExit(f"no training samples in {a.root}/data/{a.data}/{a.set}")
    print(f"train {len(train)} samples, val {len(val)}, device {device}, bf16 {use_bf16}, data on device "
          f"{on_device}", flush=True)

    model = model_lib.RayTransformer(a.width, a.heads, a.enc, a.dec, a.freqs, geometry_bias={"box": True}.get(a.geometry_bias, a.geometry_bias or False),
                                     refiner=a.refiner, hit_features=a.hit_features).to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=a.lr, weight_decay=a.wd, fused=device == "cuda")
    # The training step's model: fused by torch.compile on CUDA (LayerNorm, GELU, residual adds and the bias adds are
    # memory passes over [B*R, W] activations otherwise). Validation uses the eager module (other shapes).
    if device == "cuda" and not a.no_compile:
        forward = torch.compile(model) if a.compile_mode == "default" else torch.compile(model, mode=a.compile_mode)
    else:
        forward = model
    config = {"args": vars(a), "model": model.config}
    (run_dir / "config.json").write_text(json.dumps(config, indent=1))

    step, best = 0, -math.inf
    last = run_dir / "last.pt"
    if last.exists():
        ckpt = torch.load(last, map_location="cpu", weights_only=True)
        model.load_state_dict(ckpt["model"])
        opt.load_state_dict(ckpt["optimizer"])
        step, best = int(ckpt["step"]), float(ckpt["best_psnr"])
        torch.set_rng_state(ckpt["rng"])
        print(f"resumed from step {step}", flush=True)
    elif a.init:
        src = torch.load(Path(a.root) / "runs" / a.init / "last.pt", map_location="cpu", weights_only=True)
        model.load_state_dict(src["model"])
        print(f"initialised from run {a.init}", flush=True)

    batch_seed = a.seed * 1_000_003 + step     # a resumed run doesn't repeat its first part's batches
    if on_device:
        on = data.DeviceSamples(train, device, detail=a.detail_frac > 0)
        gen = torch.Generator(device=device).manual_seed(batch_seed)

        def next_batch() -> dict:
            return data.sample_batch_device(on, gen, a.batch, a.rays, jitter=not a.no_jitter, patch=a.patch,
                                            detail_frac=a.detail_frac)
    else:
        if a.patch or a.detail_frac:
            raise SystemExit("--patch (and --refiner) and --detail-frac need the data on the device")
        stream = data.BatchStream(train, a.batch, a.rays, seed=batch_seed, jitter=not a.no_jitter)
        loader = iter(torch.utils.data.DataLoader(stream, batch_size=None, num_workers=workers))

        def next_batch() -> dict:
            return {k: v.to(device, non_blocking=True) for k, v in next(loader).items()}
    log = open(run_dir / "log.jsonl", "a", buffering=1)

    def write(entry: dict) -> None:
        line = json.dumps(entry)
        log.write(line + "\n")
        print(line, flush=True)

    def checkpoint(name: str | None) -> None:
        state = {"model": model.state_dict(), "optimizer": opt.state_dict(), "step": step, "config": config,
                 "rng": torch.get_rng_state(), "best_psnr": best}
        for n in ([name] if name else []) + ["last"]:
            torch.save(state, run_dir / f"{n}.pt")
        if on_checkpoint:
            on_checkpoint()

    t0, loss_sum, loss_n = time.perf_counter(), 0.0, 0
    while step < a.steps:
        lr = learning_rate(step, a)
        for g in opt.param_groups:
            g["lr"] = lr
        model.train()
        b = next_batch()
        with torch.autocast(device, dtype=torch.bfloat16, enabled=use_bf16):
            out = forward(b["tokens"], b["mask"], b["rays"], patch=a.patch)
        out = out.float()
        err = (out - torch.log1p(b["target"])).abs()
        loss = (err * b["weight"][..., None]).mean() if "weight" in b else err.mean()
        if a.display_weight > 0:
            loss = loss + a.display_weight * torch.nn.functional.l1_loss(
                torch_display(model.to_radiance(out)), torch_display(b["target"]))
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), a.clip)
        opt.step()
        step += 1
        loss_sum, loss_n = loss_sum + loss.detach(), loss_n + 1   # no host sync per step

        if step % a.log_every == 0 or step == a.steps:
            dt = time.perf_counter() - t0
            write({"step": step, "loss": float(loss_sum) / loss_n, "lr": lr, "steps_per_s": loss_n / dt,
                   "rays_per_s": loss_n * a.batch * a.rays / dt})
            t0, loss_sum, loss_n = time.perf_counter(), 0.0, 0
        if step % a.val_every == 0 or step == a.steps:
            psnr, ssim = validate(model, val, device)
            write({"step": step, "val_psnr": psnr, "val_ssim": ssim})
            if psnr > best:
                best = psnr
                torch.save({"model": model.state_dict(), "step": step, "config": config, "best_psnr": best},
                           run_dir / "best.pt")
            t0 = time.perf_counter()
        if step % a.checkpoint_every == 0 or step == a.steps:
            checkpoint(f"step-{step}")
            t0 = time.perf_counter()
    log.close()


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    main()
