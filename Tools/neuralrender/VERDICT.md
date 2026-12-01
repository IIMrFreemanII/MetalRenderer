# Phase P verdict: go, with the geometry bias (2026-11-30)

Question: does a scene-token transformer with a per-ray decoder ("option 2") learn to render rooms well enough to bring
into the engine? **Yes.** It learns visibility, shading, shadows and indirect light from path-traced pictures, holds
up on rooms harder than it was trained on, and runs in tens of milliseconds a frame on a small GPU. It does so only
with the ray-token geometry bias, which puts the ray-shape intersection in by hand (a step toward option 3). The
plain model stays too soft.

## Numbers

Display-space PSNR / SSIM on held-out rooms (test split, never trained on), 320x200, Mitsuba references at 4096 spp,
8 bounces. The floor is the training set's mean image.

| Test set | Best model (100k steps) | Plain model (100k steps) | Mean-image floor |
|---|---|---|---|
| usual, all (2048 images) | **32.77 / 0.962** | 27.44 / 0.926 | 13.73 / 0.693 |
| usual, 1-2 objects | 35.20 / 0.973 | 29.43 / 0.948 | 14.09 |
| usual, 3-5 objects | 32.63 / 0.962 | 27.42 / 0.927 | 13.70 |
| usual, 6-8 objects | 31.23 / 0.953 | 26.07 / 0.909 | 13.51 |
| crowded, 9-14 objects (1024, more objects than training) | **31.62 / 0.950** | 26.02 / 0.902 | 13.89 |
| lights, 3 lights (1024, more lights than training) | **32.75 / 0.966** | 27.07 / 0.930 | 14.28 |

- **Best model:** exact ray-shape geometry bias, width 384, 2 decoder layers (`--geometry-bias --width 384 --dec 2`),
  14.4M parameters (the plain model has 8.0M), trained on 10k rooms x 4 views.
- **Still improving:** validation was 32.1 dB at 50k steps and 34.3 at 100k. The data screen (2.5k, 5k, 10k rooms) had
  not levelled off either.
- **Generalisation:** crowded rooms lose 1.2 dB against usual rooms, and three-light rooms lose nothing.

## What moved it

20k-step screen, test PSNR on usual rooms; the control scored 25.36.

| Change | Gain |
|---|---|
| Geometry bias, oriented boxes only | +1.4 |
| Geometry bias with exact spheres and capped cylinders | +2.2 |
| ... plus width 384 and 2 decoder layers | **+3.1** (+5.3 at 100k steps) |
| Width 384 alone | +0.7 |
| 2 decoder layers instead of 4 (also faster) | +0.5 |
| 2x data (5k → 10k rooms) | +0.9 |
| 16 frequencies, 8k rays a step, 6 decoder layers | +0.1 to +0.2 |
| CNN refiner over the image | -0.3 (dropped) |

## What fails

Grids: `~/MetalRendererNeuralRendering/runs/default-vs-geom-w384.png` (reference | plain | best).

- **Sharp specular highlights** are missing: a light's small bright reflection on a glossy sphere. Metal gets a
  blurred reflection, not a sharp one.
- **Small dim objects in dark rooms** fade into the background.
- **Contact shadows** are soft.
- **The plain model** blurs edges and turns spheres, cylinders and boxes into blobs. That is the expected weakness of
  option 2, and the reason the geometry bias is part of the go.

## Cost

- **Inference:** the plain model takes 20 ms at 160x100, 72 ms at 320x200 and 296 ms at 640x400 on an L4 (PyTorch,
  bf16, not tuned). The best model's decoder does about the same work per ray (384² x 2 layers against 256² x 4); it
  has not been timed separately. M2 measures it on the M4 Max in MLX.
- **Phase P on Modal:** about $22 in all. That covers about $9.5 for the references, $1.2-1.7 per 100k-step run,
  and $6.3 for the 11-run screen.

## Recommendation

**Go to M0 (engine references), keeping the geometry bias and the best size.**

- **Before M1:** add one feature aimed at highlights, for example each ray's mirror direction against the lights'
  tokens. Grow the data to 20k rooms. Both are cheap on Modal.
- **Caveat:** Mitsuba's materials and lights differ from the engine's. These numbers show that the method learns, not
  how it will score on engine pictures. M1 retrains on engine data and puts the real-time renderer's score beside
  the net's.
- **Live use:** M2 needs the decoder at 320x200 well under a frame. If MLX on the M4 Max can't do that, the fallbacks
  are 160x100 upscaled, or the net run every few frames.

## After the verdict: first-hit and mirror-ray features (2026-12-01)

`--hit-features` (`geometry.hit_features`) gives the decoder what a one-bounce tracer knows, computed from the tokens:

- each ray's first hit, normal and mirror direction;
- per light: n.l, r.l and shadow-ray visibility;
- (version 2) where the mirror ray lands.

`--detail-frac 0.25` draws a quarter of each image's training rays from its highlight and edge pixels, with
importance weights. The evaluation now also scores highlight pixels (a 15 px white top-hat of the reference) and
edge pixels apart.

| Test set (100k steps) | Hit features v2 + detail sampling | Geometry bias only (above) |
|---|---|---|
| usual | **36.83 / 0.973** | 32.77 / 0.962 |
| crowded | **35.93 / 0.969** | 31.62 / 0.950 |
| lights | **35.85 / 0.976** | 32.75 / 0.966 |
| usual, highlight / edge pixels | 21.08 / 25.93 | not measured |

- **Fixed:** cast shadows, dim objects in dark rooms, and glints. Glints now come out bright, in the right place
  and with the light's shape, and metal spheres reflect the room.
- **Left:**
  - Metal reflections are a little soft and dim.
  - An occasional glint appears where the reference has a broad sheen.
  - A few faint seams run across spheres.
- **What it means for the engine:** in the engine, the first hit would come from the renderer's own visibility,
  so the network becomes a neural shader over it rather than a whole renderer. In this test world it is computed
  from at most 24 shapes.
