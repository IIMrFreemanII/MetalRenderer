#!/usr/bin/env python3
"""Compare the cooked, installed neutral BotConcept head with its drawings and part schedule.

Requires NumPy, Pillow and the C++17 compiler used by check_botconcept_motion.py.
--mesh is the nominal metre-space BOTCONCEPT_MESH test export. --out is a directory.
"""

import argparse
import hashlib
import json
from pathlib import Path
import tempfile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from check_botconcept import (BANDS, exterior, filled_silhouette, image_mask, nearest, rasterize,
                              reference, regional_edge, score)
from check_botconcept_motion import SurfaceKernel, component_probes


# Native image pixel centers, picked on the visible strokes in BlueprintArt/body.png. These are
# diagnostic observations independent of the model. Only compare the pictured portion of a line.
# The front view doesn't distinguish the crown lip from the inset panel at the forehead.
INK = {
    "front": {
        "visor stripe": ("visor_light", [(291, 86), (296, 88), (309, 90), (320, 90.5),
                                         (332, 90), (345, 88), (349, 86)]),
        "lower face rim": ("visor_lens", [(281, 89), (285, 101), (293, 115), (302, 126),
                                          (311, 132.5), (320, 134), (329, 132), (340, 124),
                                          (349, 112), (356, 100), (360, 88)]),
    },
    "side": {
        "visor stripe": ("visor_light", [(706, 94), (713, 92), (721, 89.5), (730, 87.5), (736, 86)]),
        "crown return": ("crown_shell", [(706, 91), (719, 85), (726, 79), (733, 67),
                                         (741, 58), (753, 49), (767, 43.5), (780, 40.5),
                                         (794, 39), (810, 39), (816, 36)]),
        "visor cheek edge": ("visor_lens", [(723.5, 141), (730, 136), (739, 125), (749, 110),
                                            (759, 90), (763, 72), (768, 58), (778, 48), (791, 41)]),
    },
}

TEMPLE_CENTER_PX = (803, 75)
# Registered millimetres per raster sample; the acceptance window and rasterization convention
# match the full-body check so residuals are comparable with the original blockout.
CANVAS = (-160, 1810, 290, 332)
MATERIAL_COLORS = {"shell": "#8794a1", "frame": "#394956", "alloy": "#ced8df",
                   "rubber": "#5e6667", "glass": "#395b86", "light": "#ffac36"}
REFERENCE_COLOR = "#00779c"
MESH_COLOR = "#d84c26"


def installed_parts(design):
    result = {}
    for p in design["parts"]:
        if p["group"] == "Head":
            prefixes = ("left_", "right_") if p["side"] == "pair" else ("",)
            for prefix in prefixes:
                result[prefix + p["id"]] = p
    return result


def drawing_points(pixels, calibration, height):
    p = np.array(pixels, dtype=float)
    scale_y = height / (calibration["floor_v_px"] - calibration["crown_v_px"])
    u = (p[:, 0] - calibration["axis_px"]) * calibration["mm_per_px_horizontal"]
    y = (calibration["floor_v_px"] - p[:, 1]) * scale_y
    return np.column_stack([CANVAS[1] - y, u - CANVAS[0]])


def feature_measurements(view, ids, by_name, calibration, height):
    features = {}
    for label, (name, pixels) in INK[view].items():
        row = dict(part=name, source_points_px=pixels)
        features[label] = row
        observed = drawing_points(pixels, calibration, height)
        selection = ids == by_name[name] if name in by_name else np.zeros_like(ids, dtype=bool)
        # The stripe trace follows the bright center; the other traces follow panel boundaries.
        sites = np.argwhere(selection if name == "visor_light" else exterior(selection))
        if len(sites) == 0:
            row["status"] = "not visible"
            continue
        trace = np.vstack([np.linspace(a, b, max(2, int(np.ceil(np.linalg.norm(b-a))) + 1))
                           for a, b in zip(observed, observed[1:])])
        gaps = nearest(trace, sites)
        row.update(traced_length_mm=round(float(np.linalg.norm(np.diff(observed, axis=0), axis=1).sum()), 2),
                   drawing_to_visible_part_p95_mm=round(float(np.percentile(gaps, 95)), 2))
    if view == "side":
        drawn = drawing_points([TEMPLE_CENTER_PX], calibration, height)[0]
        name = "left_temple_disc"
        row = dict(part=name, source_center_px=TEMPLE_CENTER_PX)
        features["temple disc center"] = row
        sites = np.argwhere(ids == by_name[name]) if name in by_name else []
        if len(sites):
            residual = np.linalg.norm(np.mean(sites, axis=0) - drawn)
            row["visible_disc_centroid_residual_mm"] = round(float(residual), 2)
        else:
            row["status"] = "not visible"
    return features


def physical_dimensions(geometry, scheduled):
    rows = {}
    for name, part in scheduled.items():
        if name not in geometry:
            rows[name] = {"status": "missing"}
            continue
        xyz = geometry[name].reshape(-1, 3)
        low, high = xyz.min(axis=0), xyz.max(axis=0)
        center, size = (low + high) / 2, high - low
        ref = np.array(part["center"], dtype=float)
        if name.startswith("right_"):
            ref[0] *= -1
        rows[name] = dict(center_mm=np.round(center, 3).tolist(), size_mm=np.round(size, 3).tolist(),
                          nominal_center_mm=ref.tolist(), nominal_size_mm=part["size"],
                          center_error_mm=np.round(center - ref, 3).tolist(),
                          size_error_mm=np.round(size - part["size"], 3).tolist())
    return rows


def front_z(triangles, x, y):
    """Most anterior surface on an orthographic XY probe, measured on triangle interiors."""
    a, b, c = triangles[:, 0], triangles[:, 1], triangles[:, 2]
    u, v = b - a, c - a
    det = u[:, 0]*v[:, 1] - u[:, 1]*v[:, 0]
    dx, dy = x - a[:, 0], y - a[:, 1]
    valid = abs(det) > 1e-12
    s = np.divide(dx*v[:, 1] - dy*v[:, 0], det, where=valid, out=np.zeros_like(det))
    t = np.divide(dy*u[:, 0] - dx*u[:, 1], det, where=valid, out=np.zeros_like(det))
    hit = valid & (s >= -1e-8) & (t >= -1e-8) & (s+t <= 1+1e-8)
    return np.max((a[:, 2] + s*u[:, 2] + t*v[:, 2])[hit]) if hit.any() else None


def temple_cheek(geometry, scheduled):
    """Compare outer-skin normals at a fixed physical spacing across the cheek below each bezel."""
    result = {}
    for side in ("left_", "right_"):
        name = side + "jaw_rail"
        bezel = scheduled.get(side + "temple_bezel")
        if name not in geometry or bezel is None:
            continue
        _, cy, cz = bezel["center"]
        bore_radius = bezel["size"][1] / 2
        # The three-quarter view exposes a crease from the bore's bottom toward the face.
        # Probe its lower-anterior sector, leaving room for both normal stencils at the bore.
        outer = int(np.ceil(bore_radius + 22))
        dy = np.arange(-outer, 0)
        dz = np.arange(-outer, outer + 1)
        radius = np.hypot(dy[:, None], dz)
        angle_from_bottom = np.degrees(np.arctan2(dz, -dy[:, None]))
        patch = ((radius >= bore_radius + 3.5) & (radius < bore_radius + 19.5) &
                 (angle_from_bottom >= -15.) & (angle_from_bottom <= 65.))
        # Reuse the depth probe in YZ. The deepest outward hit skips the inner shell wall.
        tris = geometry[name][:, :, [1, 2, 0]].copy()
        if side == "right_":
            tris[:, :, 2] *= -1
        depths = np.full(patch.shape, np.nan)
        lo, hi = tris[:, :, 0].min(axis=1), tris[:, :, 0].max(axis=1)
        for i, y in enumerate(cy + dy):
            row = tris[(lo <= y) & (hi >= y)]
            for j, z in enumerate(cz + dz):
                hit = front_z(row, y, z)
                if hit is not None:
                    depths[i, j] = hit
        sy, sz = np.gradient(depths)  # one mm in either direction
        normals = np.stack([np.ones_like(sy), -sy, -sz], axis=-1)
        normals /= np.linalg.norm(normals, axis=-1, keepdims=True)
        def angle(a, b):
            return np.degrees(np.arccos(np.clip((a*b).sum(axis=-1), -1, 1)))
        turns = np.full(patch.shape, np.nan)
        turns[1:-1, 1:-1] = np.maximum(angle(normals[:-2, 1:-1], normals[2:, 1:-1]),
                                         angle(normals[1:-1, :-2], normals[1:-1, 2:]))
        valid = patch & np.isfinite(turns)
        stats = dict(grid_mm=1, normal_spacing_mm=2, radial_offsets_from_bezel_mm=[3.5, 19.5],
                     angles_from_bottom_toward_front_deg=[-15, 65],
                     patch_sites=int(patch.sum()), measured_sites=int(valid.sum()))
        if valid.any():
            worst = np.unravel_index(np.argmax(np.where(valid, turns, -1)), turns.shape)
            stats.update(p95_deg=round(float(np.percentile(turns[valid], 95)), 2),
                         maximum_deg=round(float(turns[worst]), 2),
                         worst_yz_mm=[float(cy + dy[worst[0]]), float(cz + dz[worst[1]])])
        result[name] = stats
    return result


def construction_probes(geometry, scheduled):
    results = {}
    if "sensor_bar" in geometry:
        bar = geometry["sensor_bar"]
        front = float(bar[:, :, 2].max())
        holes = []
        for name, part in scheduled.items():
            if not part["id"].startswith("sensor_lens_"):
                continue
            x, y, _ = part["center"]
            x = -x if name.startswith("right_") else x
            floor = front_z(bar, x, y)
            holes.append(dict(lens=name, center_xy_mm=[x, y],
                              seat_depth_mm=None if floor is None else round(front - float(floor), 3)))
        results["sensor_recess_centers"] = holes
    if "cranial_frame" in geometry:
        # Probe strictly inside the 108 x 76 service opening at Y1690; retain the rear carrier.
        # Points are independent sightlines: this is a sample of the cutter footprint.
        blocked = []
        samples = 0
        for x in range(-51, 52, 6):
            for y in range(1655, 1726, 5):
                samples += 1
                z = front_z(geometry["cranial_frame"], x, y)
                if z is not None and float(z) > 32.01:
                    blocked.append([x, y, round(float(z), 3)])
        results["service_opening"] = dict(samples=samples, cutter_starts_z_mm=32,
            obstructed_samples=len(blocked), obstructing_frame_hits_xyz_mm=blocked)
    if "neck_seal" in geometry:
        seal = geometry["neck_seal"]
        grooves = []
        for y in [1536, 1544, 1552]:
            depths = [transverse_section(seal, 1, s) for s in (y-0.8, y, y+0.8)]
            if all(len(d) for d in depths):
                before, center, after = [float(d[:, :, 1].min()) for d in depths]
                grooves.append(dict(y_mm=y, rear_recess_mm=round(center - (before + after)/2, 3)))
        results["rear_seal_grooves"] = grooves
    return results


def projected_aperture(triangles, center):
    """Largest circular ray bundle about the nominal X axis passing through the entire bezel."""
    tri = triangles[:, :, 1:] - np.array(center[1:])
    edges = np.roll(tri, -1, axis=1) - tri
    def cross(a, b):
        return a[..., 0] * b[..., 1] - a[..., 1] * b[..., 0]
    signs = cross(edges, -tri)
    area = cross(edges[:, 0], edges[:, 1])
    contains = ((np.min(signs, axis=1) >= -1e-9) | (np.max(signs, axis=1) <= 1e-9)) & (abs(area) > 1e-9)
    if np.any(contains):
        return 0.
    lengths2 = (edges * edges).sum(axis=2)
    along = np.divide(-(tri * edges).sum(axis=2), lengths2,
                      out=np.zeros_like(lengths2), where=lengths2 > 0).clip(0, 1)
    return 2 * float(np.linalg.norm(tri + along[:, :, None] * edges, axis=2).min())


def transverse_section(triangles, axis, station):
    """Intersect the cooked triangle sides with an open half-space boundary."""
    tri = triangles[(triangles[:, :, axis].min(axis=1) < station) &
                    (station <= triangles[:, :, axis].max(axis=1))]
    following = np.roll(tri, -1, axis=1)
    crossed = (tri[:, :, axis] < station) != (following[:, :, axis] < station)
    a, b = tri[crossed], following[crossed]
    t = (station - a[:, axis]) / (b[:, axis] - a[:, axis])
    xyz = a + (b - a) * t[:, None]
    return np.delete(xyz, axis, axis=1).reshape(-1, 2, 2)


def segment_gap(a, b):
    """Minimum Euclidean distance between two sets of 2-D segments, including crossings."""
    def cross(x, y):
        return x[..., 0] * y[..., 1] - x[..., 1] * y[..., 0]

    def endpoint_gap(points, starts, edges):
        delta = points - starts
        length2 = (edges * edges).sum(axis=-1)
        numer = (delta * edges).sum(axis=-1)
        t = np.divide(numer, length2, out=np.zeros_like(numer), where=length2 > 0).clip(0, 1)
        return np.linalg.norm(delta - t[..., None] * edges, axis=-1).min()

    p, q = a[:, None, 0], b[None, :, 0]
    e, f = a[:, None, 1] - p, b[None, :, 1] - q
    determinant = cross(e, f)
    valid = abs(determinant) > 1e-12
    t = np.divide(cross(q-p, f), determinant, out=np.zeros_like(determinant), where=valid)
    u = np.divide(cross(q-p, e), determinant, out=np.zeros_like(determinant), where=valid)
    if np.any(valid & (t >= 0) & (t <= 1) & (u >= 0) & (u <= 1)):
        return 0.
    return float(min(endpoint_gap(p, q, f), endpoint_gap(p+e, q, f),
                     endpoint_gap(q, p, e), endpoint_gap(q+f, p, e)))


def crown_seam_samples(geometry, design):
    """Measure actual surface cross-sections across the authored crown/visor seam span."""
    seam = next(s for s in design["shared_interfaces"]["seams"] if s["id"] == "crown_visor")
    a, b = seam["parts"]
    if a not in geometry or b not in geometry:
        return {"status": "missing"}
    x = np.array(seam["centerline_mm"])[:, 0]
    samples = []
    for station in np.linspace(x.min(), x.max(), 23)[1:-1]:
        crown = transverse_section(geometry[a], 0, station)
        visor = transverse_section(geometry[b], 0, station)
        gap = segment_gap(crown, visor) if len(crown) and len(visor) else None
        samples.append(dict(x_mm=round(float(station), 3), gap_mm=None if gap is None else round(gap, 3)))
    return dict(target_mm=seam["gap_mm"], method="Minimum YZ surface separation on each X section, excluding the seam endpoints.",
                samples=samples)


def clearances(geometry, design):
    pairs = [("crown_shell", "visor_lens"), ("visor_lens", "visor_light"),
             ("neck_collar", "breastplate")]
    for side in ("left_", "right_"):
        pairs += [("visor_lens", side + "jaw_rail"), (side + "temple_disc", side + "temple_bezel")]
    rows = []
    with tempfile.TemporaryDirectory() as folder:
        kernel = SurfaceKernel(folder)
        trees = {}
        try:
            for a, b in pairs:
                if a not in geometry or b not in geometry:
                    rows.append(dict(parts=[a, b], status="missing"))
                    continue
                for name in (a, b):
                    if name not in trees:
                        trees[name] = kernel.tree(geometry[name], component_probes(geometry[name]))
                gap = kernel.lib.motion_gap(trees[a], trees[b])
                rows.append(dict(parts=[a, b], minimum_triangle_gap_mm=round(gap, 3)))
        finally:
            for tree in trees.values():
                kernel.lib.motion_free(tree)
    bezel = next(p for p in design["parts"] if p["id"] == "temple_bezel")
    for side in ("left_", "right_"):
        for part_id, bore in [(bezel["id"], 33), ("jaw_rail", 47)]:
            name = side + part_id
            if name in geometry:
                rows.append(dict(part=name, nominal_clear_bore_diameter_mm=bore, axis="X",
                                 axial_clear_bore_diameter_mm=round(projected_aperture(geometry[name], bezel["center"]), 3)))
    return rows


def draw_sheet(view, art, ids, scheduled, by_name, ref_edge, actual_edge, cal, height, score_row, outfile):
    scale = 3
    size = (art.width * scale, art.height * scale)
    reference_panel = Image.blend(art, Image.new("RGB", art.size, "white"), 0.18).resize(size)
    # Three pixels per source millimetre are for display; the measurement is performed at 1 px/mm.
    for edge, color in [(ref_edge, REFERENCE_COLOR), (actual_edge, MESH_COLOR)]:
        mask = image_mask(edge).resize(size, Image.Resampling.NEAREST)
        reference_panel.paste(color, mask=mask)
    labels = Image.new("RGB", art.size, "#f7f9fa")
    labels.paste("#e1e5e9", mask=image_mask(ids != 0))
    for name, p in scheduled.items():
        if name in by_name:
            mask = ids == by_name[name]
            labels.paste(MATERIAL_COLORS[p["material"]], mask=image_mask(mask))
            labels.paste("#344657", mask=image_mask(exterior(mask)))
    labels = labels.resize(size, Image.Resampling.NEAREST)
    pen = ImageDraw.Draw(labels)
    for _, pixels in INK[view].values():
        points = drawing_points(pixels, cal, height)
        pen.line([(x * scale, y * scale) for y, x in points], fill="#ff79ad", width=3)
    if view == "side":
        y, x = drawing_points([TEMPLE_CENTER_PX], cal, height)[0] * scale
        pen.line((x-9, y, x+9, y), fill="#ff79ad", width=3)
        pen.line((x, y-9, x, y+9), fill="#ff79ad", width=3)
    sheet = Image.new("RGB", (2 * size[0] + 36, size[1] + 142), "white")
    sheet.paste(reference_panel, (10, 69))
    sheet.paste(labels, (size[0] + 25, 69))
    pen = ImageDraw.Draw(sheet)
    font = ImageFont.load_default(size=23)
    pen.text((12, 10), f"BotConcept head   /   {view} elevation", fill="#263647", font=font)
    pen.text((12, 41), "Registered drawing and cooked silhouette", fill="#263647", font=font)
    pen.text((size[0] + 25, 41), "Visible part IDs and drawn panel traces", fill="#263647", font=font)
    y = size[1] + 84
    pen.text((14, y), "Drawing edge", fill=REFERENCE_COLOR, font=font)
    pen.text((178, y), "Mesh edge", fill=MESH_COLOR, font=font)
    p95 = score_row.get("symmetric_p95_mm", "unmeasurable")
    pen.text((320, y), f"Head silhouette p95   {p95} mm", fill="#263647", font=font)
    pen.text((size[0] + 25, y), "Pink   drawing traces", fill="#b12667", font=font)
    pen.text((size[0] + 295, y), "Blue   visor", fill="#395b86", font=font)
    pen.text((size[0] + 470, y), "Orange   emitter", fill="#925310", font=font)
    sheet.save(outfile)


def compare(previous, current):
    if previous["reference"] != current["reference"] or previous["scored_y_mm"] != list(current["scored_y_mm"]):
        raise ValueError("Baseline and current head reports must use the same drawing and height band")
    result = dict(baseline_mesh_sha256=previous["mesh_sha256"],
                  restored_instances=sorted(set(previous["missing_instances"])-set(current["missing_instances"])), views={})
    for view, now in current["views"].items():
        old = previous["views"][view]
        metrics = {}
        def add(name, before, after, key):
            if key in before and key in after:
                metrics[name] = {"before_mm": before[key], "after_mm": after[key], "change_mm": round(after[key]-before[key], 2)}
        add("silhouette p95", old["silhouette"], now["silhouette"], "symmetric_p95_mm")
        for name, feature in now["feature_residuals"].items():
            earlier = old["feature_residuals"].get(name, {})
            add(name, earlier, feature, "drawing_to_visible_part_p95_mm")
            add(name, earlier, feature, "visible_disc_centroid_residual_mm")
        result["views"][view] = metrics
    # Older reports predate the cheek probe. Only compare the same complete physical patch.
    for name, after in current.get("temple_cheek_normal_turn", {}).items():
        before = previous.get("temple_cheek_normal_turn", {}).get(name, {})
        fields = ("grid_mm", "normal_spacing_mm", "angles_from_bottom_toward_front_deg",
                  "radial_offsets_from_bezel_mm", "patch_sites")
        if (any(before.get(k) != after[k] for k in fields) or
                any(row.get("measured_sites") != after["patch_sites"] for row in (before, after))):
            continue
        result.setdefault("temple_cheek_normal_turn", {})[name] = {
            key: dict(before_deg=before[key], after_deg=after[key], change_deg=round(after[key]-before[key], 2))
            for key in ("p95_deg", "maximum_deg")
        }
    return result


def analyze(args):
    design = json.loads(args.blueprint.read_text())
    raw = args.mesh.read_bytes()
    mesh = json.loads(raw)
    points = np.asarray(mesh["positions"], dtype=np.float64) * 1000
    indices = np.asarray(mesh["indices"])
    if (points.ndim != 2 or points.shape[1] != 3 or not np.isfinite(points).all()
            or indices.ndim != 1 or not len(indices) or len(indices) % 3
            or not np.issubdtype(indices.dtype, np.integer) or indices.min() < 0 or indices.max() >= len(points)):
        raise ValueError("Invalid mesh positions or triangle indices")
    triangles = indices.reshape(-1, 3)
    if len(mesh["triangleParts"]) != len(triangles):
        raise ValueError("Head checks need a part ID on every cooked triangle")
    names, ids = np.unique(mesh["triangleParts"], return_inverse=True)
    ids = ids.reshape(-1) + 1
    by_name = dict(zip(names.tolist(), range(1, len(names) + 1)))
    scheduled = installed_parts(design)
    geometry = {n: points[triangles[ids == ident]] for n, ident in by_name.items()
                if n in scheduled or n == "breastplate"}
    registration = design["registration"]
    drawing = Image.open(args.blueprint.parent / registration["reference"]).convert("RGB")
    if drawing.size != tuple(registration["source_size_px"]):
        raise ValueError("Registered artwork size differs from the blueprint")
    nominal = design["nominal_height_mm"]
    checks = design["pose_plan"]["blockout"]["checks"]
    limit = next(c["max_mm"] for c in checks if c["metric"] == "symmetric contour distance p95")
    height_limit = next(c["max_mm"] for c in checks if c["metric"] == "overall standing height error")
    crown = float(geometry["crown_shell"][:, :, 1].max()) if "crown_shell" in geometry else None
    result = dict(mesh_sha256=hashlib.sha256(raw).hexdigest(), reference=registration["reference"],
                  units="mm", raster_px_per_mm=1, silhouette_target_p95_mm=limit, scored_y_mm=BANDS["head"],
                  crown_height_mm=crown, crown_height_target_mm=nominal, crown_height_tolerance_mm=height_limit,
                  crown_height_status="pass" if crown is not None and abs(crown-nominal) <= height_limit else "miss",
                  illustration_uncertainty="Features traced to approximately one native pixel (1.5–2.0 mm); line weight and occlusion add uncertainty. Full-body and head-detail drawings are separately scaled. Interior feature residuals are diagnostic.",
                  dimension_method="Axis-aligned extents of all cooked triangle vertices. Fitted exterior stations can differ from construction envelopes.",
                  clearance_method="Minimum distance anywhere on each pair of cooked surfaces; zero indicates contact, crossing or containment. A global minimum does not measure seam width along its full length.",
                  missing_instances=sorted(scheduled.keys()-geometry.keys()),
                  dimensions=physical_dimensions(geometry, scheduled), clearances=clearances(geometry, design),
                  construction_probes=construction_probes(geometry, scheduled),
                  temple_cheek_normal_turn=temple_cheek(geometry, scheduled),
                  crown_visor_seam=crown_seam_samples(geometry, design), views={})
    groups = {by_name[name]: "Head" for name in geometry if name in scheduled}
    args.out.mkdir(parents=True, exist_ok=True)
    # Keep all potential occluders and every crossing triangle in the projected slab.
    tri_y = points[triangles, 1]
    active = (tri_y.max(axis=1) >= CANVAS[1] - CANVAS[3]) & (tri_y.min(axis=1) <= CANVAS[1])
    for view, cal in registration["drawing_to_world"].items():
        ref, art = reference(drawing, view, cal, 200, nominal, CANVAS)
        id_image = rasterize(points, triangles[active], ids[active], view, CANVAS)
        solid = filled_silhouette(id_image != 0)
        ref_edge, mesh_edge = exterior(ref), exterior(solid)
        a = regional_edge(ref_edge, ref, CANVAS, "head", view)
        b = regional_edge(mesh_edge, solid, CANVAS, "head", view, id_image, groups)
        silhouette = score(a, b, limit)
        result["views"][view] = dict(silhouette=silhouette,
            visible_area_mm2={name:int(np.count_nonzero(id_image == ident)) for name, ident in by_name.items()
                              if name in scheduled},
            native_mm_per_pixel=[cal["mm_per_px_horizontal"], round(nominal/(cal["floor_v_px"]-cal["crown_v_px"]), 4)],
            feature_residuals=feature_measurements(view, id_image, by_name, cal, nominal))
        draw_sheet(view, art, id_image, scheduled, by_name, a, b, cal, nominal, silhouette,
                   args.out / (view + "-head.png"))
    if args.baseline_report:
        result["comparison"] = compare(json.loads(args.baseline_report.read_text()), result)
    (args.out / "measurements.json").write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("mesh", "blueprint", "out"):
        parser.add_argument("--"+name, type=Path, required=True)
    parser.add_argument("--baseline-report", type=Path, help="Earlier measurements.json for the same view registration")
    parser.add_argument("--require-pass", action="store_true",
                        help="require complete head inventory and the blueprint's crown height and silhouette gates")
    args = parser.parse_args()
    result = analyze(args)
    print("Missing head instances:", result["missing_instances"])
    print("Crown:", result["crown_height_mm"], "mm", result["crown_height_status"])
    for view, data in result["views"].items():
        print(view, data["silhouette"])
    if args.require_pass and (result["missing_instances"] or result["crown_height_status"] != "pass" or any(
            v["silhouette"]["status"] != "pass" for v in result["views"].values())):
        raise SystemExit(1)
