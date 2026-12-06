#!/usr/bin/env python3
"""Measure BotConcept hand contact fixtures on a neutral cooked mesh in metres.

Uses the pinch seed and control windows in bot-dimensions.json. A 35 x 140 mm
cylinder is placed across the distal palm for the grasp. All reported lengths
are in registered mm. Requires NumPy and a C++ compiler for the surface kernel.
"""
import argparse
import json
from pathlib import Path
import tempfile

import numpy as np

from check_botconcept_motion import SurfaceKernel


DIGITS = ("Index", "Middle", "Ring", "Pinky", "Thumb")


def rotation(x, z):
    """Z saddle opposition followed by flexion about its carried -X."""
    x, z = np.deg2rad([-x, z])
    cx, sx, cz, sz = np.cos(x), np.sin(x), np.cos(z), np.sin(z)
    return np.array([[cz, -sz*cx, sz*sx], [sz, cz*cx, -cz*sx], [0., sx, cx]])


class Hand:
    def __init__(self, export, blueprint, side):
        ids = np.asarray(export["triangleParts"])
        coords = np.asarray(export["positions"]) * 1000
        triangles = coords[np.reshape(export["indices"], (-1, 3))]
        self.parts = {p["id"]: p for p in blueprint["parts"] if p["group"] == "Hand"}
        self.tris = {}
        self.points = {}
        self.pivots = {}
        self.side = side
        for name in self.parts:
            tri = triangles[ids == side.lower() + "_" + name]
            if len(tri):
                # Express each cooked side in its own anatomical frame for matching mirrored controls.
                if side == "Right":
                    tri = tri[:, [0, 2, 1]].copy()
                    tri[:, :, 0] *= -1
                self.tris[name] = tri
                self.points[name] = np.unique(tri.reshape(-1, 3), axis=0)
        for bone in (p["bone"] for p in blueprint["digit_pivots"]):
            p = np.array(export["pivots"][bone.replace("Left", side)]) * 1000
            if side == "Right":
                p[0] *= -1
            self.pivots[bone] = p

    def pose(self, digit, angles):
        rot, shift = np.eye(3), np.zeros(3)
        owners = {}
        for i in range(3):
            bone = "LeftHand" + digit + str(i+1)
            p = self.pivots[bone]
            turn = rotation(angles[i], angles[3] if digit == "Thumb" and i == 0 else 0)
            shift = shift + rot @ (p - turn @ p)
            rot = rot @ turn
            owners[bone] = rot, shift
        return owners

    def apply(self, name, pose, vertices=False):
        p = self.points[name] if vertices else self.tris[name]
        frame = pose.get(self.parts[name]["bone"])
        return p if frame is None else p @ frame[0].T + frame[1]


def radial_gap(tris, center, radius):
    """Exact distance to the cylinder side for triangles within its axial span."""
    a = tris[:, :, 1:] - center
    b = np.roll(a, -1, axis=1)
    e = b-a
    cross = a[:, :, 0]*b[:, :, 1] - a[:, :, 1]*b[:, :, 0]
    # Strict inequalities exclude edge-on triangles in the YZ projection.
    if np.any(np.all(cross > 0, axis=1) | np.all(cross < 0, axis=1)):
        return -radius
    t = np.clip(-np.sum(a*e, axis=2) / np.maximum(1e-20, np.sum(e*e, axis=2)), 0, 1)
    d = a + e * t[:, :, None]
    return float(np.sqrt(np.min(np.sum(d*d, axis=2))) - radius)


def minimize(objective, starts, limits):
    """Bounded deterministic pattern search; the final mesh measurements decide acceptance."""
    best = (float("inf"), None)
    for a in starts:
        a = np.clip(np.array(a, dtype=float), 0, limits)
        f = objective(a)
        for step in (16, 8, 4, 2, 1, 0.5, 0.2, 0.1):
            for _ in range(8):
                moved = False
                for i in range(len(a)):
                    for sign in (-1, 1):
                        b = a.copy()
                        b[i] = np.clip(b[i] + step*sign, 0, limits[i])
                        if b[i] == a[i]:
                            continue
                        v = objective(b)
                        if v < f:
                            a, f, moved = b, v, True
                if not moved:
                    break
        if f < best[0]:
            best = (f, a)
    return best[1]


class Surface(SurfaceKernel):
    def gap(self, a, b):
        ta, tb = self.tree(a), self.tree(b)
        try:
            return self.lib.motion_gap(ta, tb)
        finally:
            self.lib.motion_free(ta)
            self.lib.motion_free(tb)


def part_speed(h, name, solutions):
    """Bound travel over a unit gesture interval from the articulated reach at each hinge."""
    points = h.points[name]
    bone = h.parts[name]["bone"]
    digit = next((digit for digit in DIGITS if bone.startswith("LeftHand"+digit)), None)
    speed = 0.
    if digit in solutions:
        index = int(bone[-1])-1
        current = h.pivots[bone]
        reach = np.max(np.linalg.norm(points-current, axis=1))
        for j in range(index, -1, -1):
            joint = h.pivots["LeftHand"+digit+str(j+1)]
            reach += np.linalg.norm(current-joint)
            angle = solutions[digit][j]
            if digit == "Thumb" and j == 0:
                angle += solutions[digit][3]
            speed += reach*np.deg2rad(angle)
            current = joint
    return speed



def pinch_fixture(h, plan, surface, preset=None):
    controls = plan["controls"]
    maxima = np.array([c["angle_deg"][1] for c in controls])
    seed = np.array(plan["solver_seed_deg"])
    names = ["index_distal_grip", "thumb_distal_grip"]
    def poses(a):
        return h.pose("Index", a[:3]) | h.pose("Thumb", [a[4], a[5], a[6], a[3]])
    # Derive an actual front-surface witness from each pad; pair the nearest triangles from
    # the two complete surfaces in the final check below.
    samples = []
    for name in names:
        p = h.points[name]
        samples.append(p[p[:, 2] > p[:, 2].max()-0.6].mean(axis=0))
    def objective(a):
        pose = poses(a)
        frames = [pose[h.parts[n]["bone"]] for n in names]
        n, u = [r[:, 2] for r, t in frames]
        pa, pb = [r @ p + t for (r, t), p in zip(frames, samples)]
        return np.linalg.norm(pb-pa-n*0.8) + 2.5*(1 + n@u) + 0.005*np.linalg.norm(a-seed)
    target = minimize(objective, [seed], maxima) if preset is None else np.asarray(preset)
    def gaps(t):
        pose = poses(t*target)
        return surface.gap(*(h.apply(name, pose) for name in names))
    # Stop short of penetration; test the first approach from neutral before refining.
    samples_n = int(np.ceil(max(target) / 1.0))
    ts = np.linspace(0, 1, samples_n+1)
    for i in range(1, len(ts)) if preset is None else ():
        if gaps(ts[i]) <= 0.75:
            low, high = ts[i-1:i+1]
            for _ in range(14):
                mid = (low + high)/2
                if gaps(mid) > 0.75: low = mid
                else: high = mid
            target *= (low + high)/2
            break
    # Bound all intermediate pad separations, including the final interval before contact.
    solutions = {"Index": target[:3], "Thumb": [target[4], target[5], target[6], target[3]]}
    speed = sum(part_speed(h, n, solutions) for n in names)
    pad_gaps = {t: gaps(t) for t in ts}
    pending = list(zip(ts, ts[1:]))
    pad_separation_certified = True
    while pending:
        start, end = pending.pop()
        travel = speed * (end-start)
        if (pad_gaps[start] + pad_gaps[end] - travel)/2 > 0:
            continue
        if min(pad_gaps[start], pad_gaps[end]) <= 0 or (end-start)*max(target) < 0.03:
            pad_separation_certified = False
            break
        mid = (start+end)/2
        pad_gaps[mid] = gaps(mid)
        pending.extend([(start,mid), (mid,end)])
    p = poses(target)
    a, b = [h.apply(n, p) for n in names]
    gap = surface.gap(a, b)
    # The kernel can query one face against the whole other surface. Recover witnesses at
    # the global minimum and use the least-opposed pairing when an edge has several faces.
    def witnesses(tris, other):
        candidates = []
        for tri in tris:
            if abs(surface.gap(tri[None], other) - gap) < 1e-5:
                n = np.cross(tri[1]-tri[0], tri[2]-tri[0])
                if np.linalg.norm(n) > 1e-10: candidates.append(n/np.linalg.norm(n))
        return candidates
    na, nb = witnesses(a,b), witnesses(b,a)
    normals = max((u@v for u in na for v in nb), default=None)
    links = [[n for n in h.tris if n.startswith(pre) and n.endswith("_link")] for pre in ("thumb_", "index_")]
    minimum = (float("inf"), None)
    for t in np.linspace(0, 1, int(np.ceil(max(target)))+1):
        posed = poses(target*t)
        for n in links[0]:
            for m in links[1]:
                g = surface.gap(h.apply(n, posed), h.apply(m, posed))
                if g < minimum[0]:
                    minimum = (g, [n,m,float(t)])
    passed = pad_separation_certified and 0 < gap <= 1 and normals is not None and normals <= -0.5 and minimum[0] >= 0.5
    return {"angles_in_blueprint_order_deg": target.tolist(), "status": "pass" if passed else "miss", "terminal_grip_gap_mm": gap,
            "pad_separation_certified": pad_separation_certified, "closest_faces_normal_dot_max": normals, "sampled_opposed_shell_gap_mm": minimum[0],
            "worst_shell_pair_and_fraction": minimum[1], "maximum_sample_increment_deg": 1.0}


def grasp_fixture(h, plan, preset=None):
    radius = 17.5
    palm_pads = plan["checks"][2]["part_ids"]
    knuckle = h.points["middle_knuckle_pad"]
    y = knuckle[:, 1].max() + 1.0   # just proximal to the distal palm crest
    center = np.array([y, max(h.points[n][:, 2].max() for n in palm_pads) + radius])
    # Seat the prop at 0.35 mm from the nearest cooked palm pad in its neutral fixture.
    for _ in range(4):
        gap = min(radial_gap(h.tris[n], center, radius) for n in palm_pads)
        center[1] += 0.35-gap
    controls = plan["controls"]
    solutions = {}
    for digit in DIGITS:
        names = [n for n in h.tris if h.parts[n]["bone"].startswith("LeftHand"+digit)]
        pad = digit.lower() + "_distal_grip"
        links = [n for n in names if n != pad]
        limits = [c["angle_deg"][1] for c in controls if c["bone"].startswith("LeftHand"+digit)]
        if digit == "Thumb": limits = limits[1:] + limits[:1]
        if preset is not None:
            values = [angle for angle,c in zip(preset, controls) if c["bone"].startswith("LeftHand"+digit)]
            solutions[digit] = np.array(values[1:]+values[:1] if digit == "Thumb" else values)
            continue
        def objective(a):
            p = h.pose(digit, a)
            def closest(n):
                q = h.apply(n, p, True)[:, 1:] - center
                return np.sqrt(np.min(np.sum(q*q, axis=1))) - radius
            gap = closest(pad)
            hard = min(closest(n) for n in links)
            return abs(gap-0.55) + 12*max(0,1.0-hard) + 20*max(0,-gap) + 0.001*np.sum(a)
        starts = [np.array(limits)*v for v in (0.33, 0.58, 0.85)]
        if digit == "Thumb": starts += [[0,0,0,0], [0,1,1,12], [0,36,0,38], [15,40,45,75]]
        solutions[digit] = minimize(objective, starts, limits)
    contacts = {}
    min_shell = (float("inf"), None)
    min_pad = (float("inf"), None)
    min_axial_slack = float("inf")
    axis_x = h.pivots["LeftHandMiddle1"][0] + 8  # centre of the cylinder over the four-finger palm
    lipschitz = {name: part_speed(h, name, solutions) for name in h.points}
    extent = max(np.max(a) for a in solutions.values())
    grid = np.linspace(0, 1, int(np.ceil(extent))+1)
    def pose_at(t):
        pose = {}
        for digit, a in solutions.items():
            pose.update(h.pose(digit, a*t))
        return pose

    def distance(name, pose):
        tri = h.apply(name, pose)
        # A positive axial margin certifies that the infinite-cylinder side distance also
        # describes the finite prop. A negative margin leaves that contact unverified.
        axial_slack = 70 - np.max(abs(tri[:, :, 0]-axis_x))
        return radial_gap(tri, center, radius), axial_slack

    samples = {name: {} for name in h.tris}
    for t in grid:
        pose = pose_at(t)
        for name in h.tris:
            samples[name][t] = distance(name, pose)

    unverified = []
    for name, by_time in samples.items():
        rubber = h.parts[name]["shape"] == "pad"
        threshold = 0 if rubber else 0.5
        pending = list(zip(grid, grid[1:]))
        while pending:
            start, end = pending.pop()
            g0, s0 = by_time[start]
            g1, s1 = by_time[end]
            travel = lipschitz[name] * (end-start)
            if min(g0,g1) < threshold or min(s0,s1) < 0:
                unverified.append(name)
                break
            if (g0+g1-travel)/2 >= threshold and (s0+s1-travel)/2 >= 0:
                continue
            if (end-start)*extent < 0.03:
                unverified.append(name)
                break
            mid = (start+end)/2
            by_time[mid] = distance(name, pose_at(mid))
            pending.extend([(start,mid), (mid,end)])
        t = min(by_time, key=lambda t: by_time[t][0])
        gap = by_time[t][0]
        min_axial_slack = min(min_axial_slack, min(v[1] for v in by_time.values()))
        if rubber:
            contacts[name] = by_time[1][0]
            if gap < min_pad[0]: min_pad = (gap, [name, float(t)])
        elif gap < min_shell[0]:
            min_shell = (gap, [name, float(t)])
    grip_counts = [sum(0 <= contacts[n] <= 1 for n in check["part_ids"])
                   for check in plan["checks"][:3]]
    passed = (not unverified and all(count >= check["minimum_contacts"]
                                      for count,check in zip(grip_counts,plan["checks"][:3])))
    return {"angles_deg_flex1_flex2_flex3_then_thumb_opposition": {k:a.tolist() for k,a in solutions.items()},
            "status": "pass" if passed else "unverified", "uncertified_sweeps": unverified,
            "cylinder_center_mm": [axis_x if h.side == "Left" else -axis_x,*center], "cylinder_radius_mm": radius, "cylinder_length_mm": 140,
            "minimum_axial_end_margin_mm": min_axial_slack,
            "terminal_pad_gaps_mm": contacts, "sampled_min_hard_clearance_mm": min_shell[0],
            "worst_shell_and_fraction": min_shell[1], "sampled_min_pad_gap_mm": min_pad[0],
            "worst_pad_and_fraction": min_pad[1], "maximum_sample_increment_deg": 1.0}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mesh", type=Path, required=True)
    parser.add_argument("--blueprint", type=Path, default=Path("Assets/Characters/BotConcept/bot-dimensions.json"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--preset-angles", type=Path, help="Check existing hand-poses.json gestures instead of solving")
    parser.add_argument("--hand-angles", type=Path, help="Write solved angles for check_botconcept_motion.py")
    parser.add_argument("--require-pass", action="store_true")
    args = parser.parse_args()
    mesh = json.loads(args.mesh.read_text())
    design = json.loads(args.blueprint.read_text())
    plans = {p["id"]:p for p in design["pose_plan"]["poses"]}
    result = {}
    presets = json.loads(args.preset_angles.read_text()) if args.preset_angles else {}
    if args.preset_angles:
        for gesture in ("pinch", "grasp"):
            controls = plans[gesture]["controls"]
            angles = presets[gesture]
            if len(controls) != len(angles) or not all(c["angle_deg"][0] <= a <= c["angle_deg"][1]
                                                        for c,a in zip(controls,angles)):
                parser.error(f"Invalid {gesture} controls in {args.preset_angles}")
    with tempfile.TemporaryDirectory() as folder:
        surface = Surface(folder)
        for side in ("Left", "Right"):
            h = Hand(mesh, design, side)
            result[side] = {"pinch": pinch_fixture(h, plans["pinch"], surface, presets.get("pinch")),
                            "grasp": grasp_fixture(h, plans["grasp"], presets.get("grasp"))}
    if args.hand_angles:
        left = result["Left"]
        a = left["grasp"]["angles_deg_flex1_flex2_flex3_then_thumb_opposition"]
        grasp = sum((a[d] for d in DIGITS[:-1]), []) + a["Thumb"][3:] + a["Thumb"][:3]
        args.hand_angles.parent.mkdir(parents=True, exist_ok=True)
        args.hand_angles.write_text(json.dumps({"pinch":left["pinch"]["angles_in_blueprint_order_deg"],
                                                "grasp":grasp}, indent=2)+"\n")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2, allow_nan=False)+"\n")
    for side in result:
        print(side, ", ".join(f"{mode} {row['status']}" for mode,row in result[side].items()))
    if args.require_pass and any(row["status"] != "pass" for poses in result.values() for row in poses.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
