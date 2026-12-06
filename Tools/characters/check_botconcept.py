#!/usr/bin/env python3
"""Compare the cooked BotConcept mesh (metres) and its registered front and side drawing.

Usage: python3 Tools/characters/check_botconcept.py --mesh mesh.json \
    --blueprint Assets/Characters/BotConcept/bot-dimensions.json --out /tmp/bot-check

Requires numpy and Pillow. Writes measurements.json, two overlays, silhouettes, and part IDs.
Add --require-pass to return a failure status for missed height or silhouette targets.
Optional mesh pivots are compared with the six registered drawing picks in measurements.json.
"""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont


# Fixed visible anatomical bands in registered design millimetres, declared independently of
# the candidate mesh. Between bands, joint drums, fingers and ambiguous transitions are unscored.
BANDS = {"head": (1550, 1820), "chest and waist": (1120, 1330), "thigh": (635, 900),
         "calf": (165, 515), "instep": (8, 115)}
PALETTE = {"drawing": (0, 111, 182), "mesh": (223, 76, 24)}


def image_mask(array):
    return Image.fromarray((array * 255).astype("uint8"))


def filled_silhouette(mask):
    # Flood only exterior background. A closed decorative cut or incidental pinhole should
    # not contribute a second outline in an external-silhouette comparison.
    filled = image_mask(mask).copy()
    ImageDraw.floodfill(filled, (0, 0), 128)
    return np.asarray(filled) != 128


def exterior(mask):
    """Take the inside edge of the complete silhouette before applying anatomical windows."""
    eroded = np.asarray(image_mask(mask).filter(ImageFilter.MinFilter(3))) > 0
    return mask & ~eroded


def reference(drawing, view, calibration, crop_width, height_mm, canvas):
    axis = calibration["axis_px"]
    floor = int(calibration["floor_v_px"])
    left = int(axis) - crop_width
    scan = drawing.crop((left, 0, left + 2 * crop_width, floor + 2))
    ink = np.asarray(scan.convert("L")) < 150
    # The across-sheet datum shares two rows with the soles. Close each footprint using
    # its last unobstructed scanline, then discard the datum. The score starts 8 mm above it.
    last = floor - 2
    ink[last + 1:] = False
    # At the baseline the side drawing shows separate forefoot and heel contacts.
    # Native x=765 lies in their visible gap; bridging them would erase the instep arch.
    separator = crop_width if view == "front" else 765 - left
    for lo, hi in [(0, separator), (separator, 2 * crop_width)]:
        hits = np.flatnonzero(ink[last, lo:hi]) + lo
        if len(hits):
            ink[last + 1:floor + 1, hits[0]:hits[-1] + 1] = True
    # Remove the outer half of the dark outline (normally 2–3 native pixels wide).
    silhouette = image_mask(filled_silhouette(ink)).filter(ImageFilter.MinFilter(3))
    mm_x = calibration["mm_per_px_horizontal"]
    mm_y = height_mm / (floor - calibration["crown_v_px"])
    xmin, ymax, width, height = canvas
    inverse = (1 / mm_x, 0, axis - left + xmin / mm_x,
               0, 1 / mm_y, floor - ymax / mm_y)
    size = (width, height)
    mask = silhouette.transform(size, Image.Transform.AFFINE, inverse, Image.Resampling.NEAREST)
    art = scan.convert("RGB").transform(size, Image.Transform.AFFINE, inverse, Image.Resampling.BILINEAR,
                                        fillcolor=(255, 255, 255))
    return np.asarray(mask) > 0, art


def rasterize(points, triangles, part_ids, view, canvas):
    """Orthographic triangle raster with per-pixel depth and stable primitive part IDs."""
    xmin, ymax, width, height = canvas
    u, depth = (points[:, 0], points[:, 2]) if view == "front" else (-points[:, 2], points[:, 0])
    vertices = np.column_stack((u - xmin, ymax - points[:, 1], depth))
    zbuffer = np.full((height, width), -np.inf, dtype=np.float32)
    ids = np.zeros((height, width), dtype=np.int32)
    for (a, b, c), part in zip(vertices[triangles], part_ids):
        x0 = max(0, int(np.ceil(min(a[0], b[0], c[0]))))
        x1 = min(width, int(np.floor(max(a[0], b[0], c[0]))) + 1)
        y0 = max(0, int(np.ceil(min(a[1], b[1], c[1]))))
        y1 = min(height, int(np.floor(max(a[1], b[1], c[1]))) + 1)
        if x0 >= x1 or y0 >= y1:
            continue
        bx, by, bz = b - a
        cx, cy, cz = c - a
        area = bx * cy - cx * by
        if abs(area) < 1e-10:
            continue
        ys, xs = np.ogrid[y0:y1, x0:x1]
        dx, dy = xs - a[0], ys - a[1]
        w1, w2 = (dx * cy - dy * cx) / area, (dy * bx - dx * by) / area
        depth = a[2] + bz * w1 + cz * w2
        crop = zbuffer[y0:y1, x0:x1]
        visible = (w1 >= -1e-7) & (w2 >= -1e-7) & (w1 + w2 <= 1 + 1e-7) & (depth > crop)
        crop[visible] = depth[visible]
        ids[y0:y1, x0:x1][visible] = part
    return ids


def runs(row):
    ends = np.flatnonzero(np.diff(np.pad(row.astype(np.int8), (1, 1))))
    return list(zip(ends[::2], ends[1::2]))


def regional_edge(full_edge, mask, canvas, region, view, ids=None, groups=None):
    """Keep only observed exterior runs, never the horizontal cut at a band limit."""
    xmin, ymax, width, height = canvas
    lo, hi = BANDS[region]
    selected = full_edge.copy()
    yy = ymax - np.arange(height)
    selected[(yy < lo) | (yy > hi)] = False
    if region == "chest and waist":
        if view == "side":
            # +Z is screen left. The arm blocks the posterior waist contour.
            selected[:, -xmin:] = False
        else:
            for row in np.flatnonzero(selected.any(axis=1)):
                for start, end in runs(mask[row]):
                    if not start <= -xmin < end:
                        selected[row, start:end] = False
    if region == "thigh" and view == "front":
        for row in np.flatnonzero(selected.any(axis=1)):
            for start, end in runs(mask[row]):
                # Reference fingers are outboard of the thigh in this height band.
                if end + xmin < -200 or start + xmin > 200:
                    selected[row, start:end] = False
    if ids is not None:
        allowed = {"head": {"Head"}, "chest and waist": {"Trunk"}, "thigh": {"Leg"},
                   "calf": {"Leg"}, "instep": {"Foot", "Leg"}}[region]
        selected &= np.isin(ids, [i for i, group in groups.items() if group in allowed])
    return selected


def nearest(samples, target):
    # At 1 px/mm exact Euclidean distances in the analysis image are millimetres.
    nearest_chunks = []
    for start in range(0, len(samples), 128):
        delta = samples[start:start + 128, None, :] - target[None, :, :]
        nearest_chunks.append(np.sqrt((delta * delta).sum(axis=2).min(axis=1)))
    return np.concatenate(nearest_chunks)


def score(drawing_edge, mesh_edge, limit):
    a, b = np.argwhere(drawing_edge), np.argwhere(mesh_edge)
    result = {"drawing_samples": len(a), "mesh_samples": len(b)}
    if not len(a) or not len(b):
        return dict(result, status="unmeasurable", reason="missing visible contour in region")
    forward, reverse = nearest(a, b), nearest(b, a)
    f, r = float(np.percentile(forward, 95)), float(np.percentile(reverse, 95))
    return dict(result, drawing_to_mesh_p95_mm=round(f, 2), mesh_to_drawing_p95_mm=round(r, 2),
                symmetric_p95_mm=round(max(f, r), 2), status="pass" if max(f, r) <= limit else "miss")


def overlay(art, drawing_edge, mesh_edge, scores, view, limit, canvas, output):
    paint = Image.blend(art, Image.new("RGB", art.size, "white"), 0.53)
    for mask, color in [(drawing_edge, PALETTE["drawing"]), (mesh_edge, PALETTE["mesh"])]:
        paint.paste(color, mask=image_mask(mask).filter(ImageFilter.MaxFilter(3)))
    sheet = Image.new("RGB", (paint.width + 205, paint.height + 150), "white")
    sheet.paste(paint, (13, 96))
    pen = ImageDraw.Draw(sheet)
    title = ImageFont.load_default(size=32)
    label = ImageFont.load_default(size=21)
    pen.text((20, 12), f"BotConcept    {view.capitalize()} elevation", fill="#172337", font=title)
    pen.text((20, 60), "Registered drawing", fill=PALETTE["drawing"], font=label)
    pen.text((225, 60), "Cooked mesh", fill=PALETTE["mesh"], font=label)
    pen.text((20, sheet.height - 38), f"1 px/mm    Visible-region target   p95 ≤ {limit:g} mm",
             fill="#31425a", font=label)
    # Match each value to its scored Y band. Unevaluated finger and joint edges stay visible
    # in the overlay without entering these measurements.
    for region, (lo, hi) in BANDS.items():
        y0, y1 = (96 + canvas[1] - hi, 96 + canvas[1] - lo)
        x = paint.width + 9
        pen.line([(x, y0), (x + 8, y0), (x + 8, y1), (x, y1)], fill="#8c97a3", width=2)
        y = (y0 + y1) // 2
        pen.text((x + 18, y - 21), region.capitalize(), fill="#172337", font=label)
        value = scores[region].get("symmetric_p95_mm")
        summary = f"{value:.1f} mm" if value is not None else "Unmeasurable"
        pen.text((x + 18, y + 8), summary, fill="#31425a", font=label)
    sheet.save(output)


def projected_pivots(pivots, registration, nominal, check):
    """Measure rig origins against the native picks; keep observations and estimates distinct."""
    joints = {}
    landmarks = {mark["bone"]: mark for mark in registration["landmarks"]}
    for bone in check["joints"]:
        mark = landmarks[bone]
        authority = mark["authority"]
        joint = {"label": mark["label"], "authority": authority, "views": {}}
        joints[bone] = joint
        p = None if bone not in pivots else np.asarray(pivots[bone], dtype=np.float64) * 1000
        if p is not None and (p.shape != (3,) or not np.isfinite(p).all()):
            raise ValueError(f"Expected three finite pivot coordinates for {bone}")
        for view, cal in registration["drawing_to_world"].items():
            # Only the side elevation directly shows the centers designated “side bearing”.
            # The wrist cuff can be picked in both views. Front bearing positions and both
            # estimates through the shoulder and hip shells are still reported as diagnostics.
            visible = authority == "wrist cuff" or (authority == "side bearing" and view == "side")
            measured = {"visible_landmark": visible, "drawing_pick_px": mark[view + "_pick_px"]}
            joint["views"][view] = measured
            if p is None:
                measured["status"] = "unmeasurable"
                continue
            mx = cal["mm_per_px_horizontal"]
            my = nominal / (cal["floor_v_px"] - cal["crown_v_px"])
            across = p[0] if view == "front" else -p[2]
            projected = np.array([cal["axis_px"] + across / mx, cal["floor_v_px"] - p[1] / my])
            residual = float(np.linalg.norm((projected - measured["drawing_pick_px"]) * [mx, my]))
            measured["projected_px"] = np.round(projected, 3).tolist()
            measured["residual_mm"] = round(residual, 3)
            measured["status"] = ("pass" if residual <= check["max_mm"] else "miss") if visible else "diagnostic"
    return {"visible_target_mm": check["max_mm"], "joints": joints}


def analyze(args):
    with args.blueprint.open() as handle:
        blueprint = json.load(handle)
    mesh_bytes = args.mesh.read_bytes()
    mesh = json.loads(mesh_bytes)
    points = np.array(mesh["positions"], dtype=np.float64) * 1000
    indices = np.array(mesh["indices"])
    if (points.ndim != 2 or points.shape[1] != 3 or not len(points) or not np.isfinite(points).all()
            or indices.ndim != 1 or not len(indices) or len(indices) % 3
            or not np.issubdtype(indices.dtype, np.integer) or indices.min() < 0 or indices.max() >= len(points)):
        raise ValueError("Expected finite XYZ positions in metres and valid flat triangle indices")
    triangles = indices.reshape(-1, 3)
    named = "triangleParts" in mesh
    parts = mesh.get("triangleParts", ["mesh"] * len(triangles))
    if len(parts) != len(triangles):
        raise ValueError("triangleParts must name every triangle")
    names, inverse = np.unique(parts, return_inverse=True)
    groups_by_name = {p["id"]: p["group"] for p in blueprint["parts"]}
    groups = {i: groups_by_name.get(n.removeprefix("left_").removeprefix("right_"))
              for i, n in enumerate(names, 1)}
    if named and not all(groups.values()):
        raise ValueError("Unrecognized part IDs: " + ", ".join(str(names[i - 1]) for i, g in groups.items() if not g))
    registration = blueprint["registration"]
    drawing = Image.open(args.blueprint.parent / registration["reference"]).convert("RGB")
    if drawing.size != tuple(registration["source_size_px"]):
        raise ValueError("Source artwork dimensions disagree with registered calibration")
    checks = blueprint["pose_plan"]["blockout"]["checks"]
    limits = {c["metric"]: c for c in checks}
    limit = limits["symmetric contour distance p95"]["max_mm"]
    nominal = blueprint["nominal_height_mm"]
    floor = float(points[:, 1].min())
    crown = float(points[:, 1].max())
    err = abs(crown - floor - nominal)
    height_limit = limits["overall standing height error"]["max_mm"]
    result = {"mesh_sha256": hashlib.sha256(mesh_bytes).hexdigest(), "reference": registration["reference"], "units": "mm", "pixels_per_mm": 1,
              "floor_y_mm": round(floor, 4), "crown_y_mm": round(crown, 4),
              "standing_height_mm": round(crown - floor, 4), "height_error_mm": round(err, 4),
              "height_target_mm": height_limit, "height_status": "pass" if err <= height_limit else "miss",
              "symmetric_p95_target_mm": limit, "height_bands_mm": BANDS,
              "method": "Fixed drawing calibration. Max of the two directed Euclidean 95th percentiles. "
                        "External ink outline shrunk by one source pixel to approximate its center. "
                        "Side chest measures the visible anterior edge. Hands and fingers, joint transitions, "
                        "occluded surfaces, and the floor baseline are excluded. "
                        "These regions sample visible exteriors in the neutral pose; they do not measure pose clearance.",
              "native_drawing_height_px": {v: c["floor_v_px"] - c["crown_v_px"]
                                           for v, c in registration["drawing_to_world"].items()},
              "full_silhouette_iou": {}, "views": {}, "part_id_legend": dict(enumerate(names.tolist(), 1))}
    if "pivots" in mesh:
        result["projected_pivots"] = projected_pivots(mesh["pivots"], registration, nominal,
                                                      limits["absolute projected joint-center residual"])
    args.out.mkdir(parents=True, exist_ok=True)
    views = registration["drawing_to_world"]
    crop_width = int(0.45 * abs(views["front"]["axis_px"] - views["side"]["axis_px"]))
    for view, calibration in views.items():
        half = int(np.ceil(max(380, np.max(np.abs(points[:, 0 if view == "front" else 2])) + 15)))
        ymax = int(np.ceil(max(nominal, crown))) + 15
        canvas = (-half, ymax, 2 * half + 1, ymax - int(np.floor(min(0, floor))) + 16)
        ref, art = reference(drawing, view, calibration, crop_width, nominal, canvas)
        ids = rasterize(points, triangles, inverse + 1, view, canvas)
        rendered = ids != 0
        solid = filled_silhouette(rendered)
        target_edge, source_edge = exterior(ref), exterior(solid)
        scores = {}
        for region in BANDS:
            a = regional_edge(target_edge, ref, canvas, region, view)
            b = regional_edge(source_edge, solid, canvas, region, view, ids if named else None, groups)
            scores[region] = score(a, b, limit)
        result["views"][view] = scores
        # Supplement the individual pass/fail gates with a full-frame diagnostic. This
        # includes the hand pose and every height; the blueprint specifies no IoU gate.
        result["full_silhouette_iou"][view] = round(float((ref & solid).sum() / (ref | solid).sum()), 5)
        overlay(art, target_edge, source_edge, scores, view, limit, canvas, args.out / f"{view}-overlay.png")
        image_mask(rendered).save(args.out / f"{view}-mesh-mask.png")
        image_mask(ref).save(args.out / f"{view}-reference-mask.png")
        Image.fromarray(ids.astype(np.uint16)).save(args.out / f"{view}-part-ids.png")
    (args.out / "measurements.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ["mesh", "blueprint", "out"]:
        parser.add_argument("--" + arg, required=True, type=Path)
    parser.add_argument("--require-pass", action="store_true",
                        help="exit unsuccessfully if any contour or height check misses its target or cannot be measured")
    args = parser.parse_args()
    result = analyze(args)
    for view, scores in result["views"].items():
        print(view, " ".join(f"{region}={s.get('symmetric_p95_mm', 'unknown')} ({s['status']})"
                             for region, s in scores.items()))
    print(f"Height {result['standing_height_mm']} mm ({result['height_status']})")
    if "projected_pivots" in result:
        for joint in result["projected_pivots"]["joints"].values():
            readings = [f"{v}={s.get('residual_mm', 'unknown')} ({s['status']})" for v, s in joint["views"].items()]
            print(joint["label"], *readings)
    if args.require_pass and (result["height_status"] != "pass" or
                              any(s["status"] != "pass" for scores in result["views"].values() for s in scores.values())):
        raise SystemExit(1)
