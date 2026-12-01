"""Evaluation: full images of a run's checkpoint against the references, by object-count bin, against a floor."""
from __future__ import annotations

import argparse
import json
import statistics
import time
from pathlib import Path

import numpy as np
import torch
from PIL import Image

import data
import display
import model as model_lib
import rays

BINS = ((1, 2), (3, 5), (6, 8), (9, 14))


def pick_device(name: str = "auto") -> str:
    if name != "auto":
        return name
    if torch.cuda.is_available():
        return "cuda"
    return "mps" if torch.backends.mps.is_available() else "cpu"


def synchronize(device: str) -> None:
    if device == "cuda":
        torch.cuda.synchronize()
    elif device == "mps":
        torch.mps.synchronize()


@torch.no_grad()
def predict(model, tokens, mask, height: int, width: int, device: str, rays_per_call: int = 16384,
            group: int = 1) -> np.ndarray:
    """Linear radiance [N,H,W,3] for tokens [N,24,32] and mask [N,24]: `group` samples encoded and decoded together,
    in calls of about `rays_per_call` rays. (Grouping 8 was no faster on an L4, 45.4 vs 42.9 ms an image: a
    16384-ray call already fills it; 2026-11-30.)"""
    model.eval()
    d = torch.from_numpy(rays.directions(width, height).reshape(-1, 3)).to(device)
    out = np.zeros((len(tokens), height * width, 3), np.float32)
    for n in range(0, len(tokens), group):
        t = torch.from_numpy(np.asarray(tokens[n:n + group], np.float32)).to(device)
        m = torch.from_numpy(np.asarray(mask[n:n + group], np.float32)).to(device)
        g = len(t)
        scene = model.encode(t, m)
        refiner = getattr(model, "refiner", None)
        if refiner is not None:   # the refiner runs over whole images: keep the log radiance and the features
            logs = torch.empty(g, len(d), 3, device=device)
            feats = torch.empty(g, len(d), model.config["width"], device=device)
        chunk = max(1, rays_per_call // g)
        for a in range(0, len(d), chunk):
            x = model.decode_features(scene, m, d[None, a:a + chunk].expand(g, -1, -1), t)
            y = model.head_out(x)
            if refiner is not None:
                logs[:, a:a + chunk], feats[:, a:a + chunk] = y, x
            else:
                out[n:n + g, a:a + chunk] = model.to_radiance(y).float().cpu().numpy()
        if refiner is not None:
            y = refiner(logs.reshape(g, height, width, 3), feats.reshape(g, height, width, -1))
            out[n:n + g] = model.to_radiance(y).float().cpu().numpy().reshape(g, -1, 3)
    return out.reshape(len(tokens), height, width, 3)


def load_model(root, run: str, step: str, device: str):
    """(model, step) from `runs/<run>/{last,best,step-N}.pt`."""
    name = step if step in ("last", "best") else f"step-{int(step)}"
    ckpt = torch.load(Path(root) / "runs" / run / f"{name}.pt", map_location="cpu", weights_only=True)
    m = model_lib.RayTransformer.from_config(ckpt["config"]["model"])
    m.load_state_dict(ckpt["model"])
    return m.to(device).eval(), int(ckpt["step"]), ckpt["config"]


def bin_name(lo: int, hi: int) -> str:
    return f"{lo}-{hi}"


def summarize(rows: list[dict]) -> list[dict]:
    """One row per object-count bin that has samples, then 'all'. Highlight and edge PSNR are pooled over the bin's
    masked pixels (`display.detail_masks`), with the share of pixels each mask covers."""
    out = []
    for name, sel in [(bin_name(lo, hi), [r for r in rows if lo <= r["objects"] <= hi]) for lo, hi in BINS] + [
            ("all", rows)]:
        if sel:
            row = {"bin": name, "n": len(sel),
                   **{k: float(np.mean([r[k] for r in sel])) for k in
                      ("net_psnr", "net_ssim", "floor_psnr", "floor_ssim")}}
            pixels = sum(r["pixels"] for r in sel)
            for m in ("highlight", "edge"):
                count = sum(r[f"{m}_n"] for r in sel)
                row[f"{m}_psnr"] = display.pooled_psnr(sum(r[f"{m}_sse"] for r in sel), count)
                row[f"{m}_share"] = count / pixels if pixels else 0.0
            out.append(row)
    return out


def error_image(net: np.ndarray, ref: np.ndarray) -> np.ndarray:
    return np.clip(4.0 * np.abs(display.to_display(net) - display.to_display(ref)), 0.0, 1.0)


def save_grid(path: Path, ref: np.ndarray, net: np.ndarray) -> None:
    """reference | net | 4 x |error|, display images side by side."""
    img = np.concatenate([display.to_display(ref), display.to_display(net), error_image(net, ref)], axis=1)
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(np.round(img * 255.0).astype(np.uint8)).save(path)


def floor_image(root, name: str, count: int) -> np.ndarray | None:
    """Mean linear image of up to `count` train samples of `usual`, or None without data."""
    shards_needed = -(-count // 256)
    train = data.Samples.load(root, name, "usual", max_shards=shards_needed, split="train").first(count)
    if len(train) == 0:
        return None
    return np.mean(train.image, axis=0, dtype=np.float64).astype(np.float32)


def bench(model, tokens, mask, device: str) -> dict[str, float]:
    """Median ms per image over 10 runs after 3 warm-ups, at three sizes."""
    out = {}
    for w, h in ((160, 100), (320, 200), (640, 400)):
        times = []
        for k in range(13):
            synchronize(device)
            t0 = time.perf_counter()
            predict(model, tokens[:1], mask[:1], h, w, device)
            synchronize(device)
            if k >= 3:
                times.append((time.perf_counter() - t0) * 1000.0)
        out[f"{w}x{h}"] = statistics.median(times)
    return out


def write_report(path: Path, run: str, step: int, config: dict, dataset: str, sets: dict, benchmark) -> None:
    lines = [f"# Evaluation of {run} at step {step}", "", f"- dataset: {dataset}",
             f"- config: `{json.dumps(config)}`", ""]
    for set, info in sets.items():
        lines += [f"## {set} ({info['split']}, {info['count']} samples)", "",
                  "| bin | n | net PSNR | net SSIM | highlight PSNR (share) | edge PSNR (share) | floor PSNR | "
                  "floor SSIM |", "|---|---|---|---|---|---|---|---|"]
        for s in info["summary"]:
            lines.append(f"| {s['bin']} | {s['n']} | {s['net_psnr']:.2f} | {s['net_ssim']:.4f} | "
                         f"{s['highlight_psnr']:.2f} ({100 * s['highlight_share']:.1f}%) | "
                         f"{s['edge_psnr']:.2f} ({100 * s['edge_share']:.1f}%) | "
                         f"{s['floor_psnr']:.2f} | {s['floor_ssim']:.4f} |")
        lines.append("")
    if benchmark:
        lines += ["## Inference time per image", "", "| size | ms |", "|---|---|"]
        lines += [f"| {k} | {v:.1f} |" for k, v in benchmark.items()]
    path.write_text("\n".join(lines) + "\n")


def main(argv=None) -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--root", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--step", default="last")
    p.add_argument("--sets", default="usual,crowded,lights")
    p.add_argument("--split", default="test")
    p.add_argument("--max", type=int, default=None)
    p.add_argument("--grids", type=int, default=16)
    p.add_argument("--floor-count", type=int, default=2000)
    p.add_argument("--bench", action="store_true")
    p.add_argument("--device", default="auto")
    a = p.parse_args(argv)
    device = pick_device(a.device)
    model, step, config = load_model(a.root, a.run, a.step, device)
    out_dir = Path(a.root) / "runs" / a.run / f"eval-{step}"
    out_dir.mkdir(parents=True, exist_ok=True)
    floor = floor_image(a.root, a.data, a.floor_count)
    if floor is None:
        print("no train data in usual: the floor is NaN")
    floor_disp = display.to_display(floor) if floor is not None else None
    results, bench_tokens = {}, None
    for set in a.sets.split(","):
        samples = data.Samples.load(a.root, a.data, set, split=a.split if set == "usual" else None)
        if len(samples) == 0:
            print(f"no data for set {set}: skipped")
            continue
        order = np.lexsort((samples.meta[:, 1], samples.meta[:, 0]))[:a.max]
        samples = samples.subset(order)
        if bench_tokens is None:
            bench_tokens = (samples.tokens[:1], samples.mask[:1])
        pred = predict(model, samples.tokens, samples.mask, samples.height, samples.width, device)
        rows = []
        for n in range(len(samples)):
            ref, net = display.to_display(samples.image[n]), display.to_display(pred[n])
            row = {"set": set, "seed": int(samples.meta[n, 0]), "view": int(samples.meta[n, 1]),
                   "objects": int(samples.objects[n]), "net_psnr": display.psnr(net, ref),
                   "net_ssim": display.ssim(net, ref), "floor_psnr": float("nan"), "floor_ssim": float("nan")}
            row["pixels"] = ref.size
            for m, mk in zip(("highlight", "edge"), display.detail_masks(ref)):
                row[f"{m}_sse"], row[f"{m}_n"] = display.masked_sse(net, ref, mk)
            if floor_disp is not None and floor_disp.shape == ref.shape:
                row["floor_psnr"], row["floor_ssim"] = display.psnr(floor_disp, ref), display.ssim(floor_disp, ref)
            rows.append(row)
            if n < a.grids:
                save_grid(out_dir / "grids" / f"{set}-{n}.png", samples.image[n].astype(np.float32), pred[n])
        results[set] = {"split": a.split if set == "usual" else "all", "count": len(rows), "rows": rows,
                        "summary": summarize(rows)}
    benchmark = bench(model, *bench_tokens, device) if a.bench and bench_tokens else None
    (out_dir / "eval.json").write_text(json.dumps(
        {"run": a.run, "step": step, "data": a.data, "device": device, "sets": results, "bench_ms": benchmark},
        indent=1))
    write_report(out_dir / "report.md", a.run, step, config, a.data, results, benchmark)
    print(f"wrote {out_dir / 'report.md'}")


if __name__ == "__main__":
    main()
