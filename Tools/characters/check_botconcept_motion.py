#!/usr/bin/env python3
"""Check the blueprint's prescribed shell sweeps on a nominal cooked drawing-mesh export.

Requires NumPy and a C++17 compiler. Example:
    python3 Tools/characters/check_botconcept_motion.py --mesh /tmp/botconcept-blockout/mesh.json \
        --out /tmp/botconcept-blockout/motion.json
Neutral input is the mesh exported by BOTCONCEPT_MESH in BotConceptBlockoutTests.
Distances are computed on indexed triangles in mm, including edge/face crossings and containment.
"""
import argparse
import ctypes as ct
import hashlib
import itertools
import json
import math
from pathlib import Path
import subprocess
import tempfile

import numpy as np

DEFAULT_BLUEPRINT = Path(__file__).resolve().parents[2] / "Assets/Characters/BotConcept/bot-dimensions.json"


class SurfaceKernel:
    def __init__(self, folder):
        lib = Path(folder) / "motion.so"
        subprocess.run(["c++", "-std=c++17", "-O3", "-shared", "-fPIC", str(Path(__file__).with_name(
            "botconcept_motion.cpp")), "-o", str(lib)], check=True)
        self.lib = ct.CDLL(str(lib))
        self.lib.motion_tree.argtypes = [ct.POINTER(ct.c_double), ct.c_int, ct.POINTER(ct.c_double), ct.c_int]
        self.lib.motion_tree.restype = ct.c_void_p
        self.lib.motion_free.argtypes = [ct.c_void_p]
        self.lib.motion_free.restype = None
        self.lib.motion_gap.argtypes = [ct.c_void_p, ct.c_void_p]
        self.lib.motion_gap.restype = ct.c_double

    def tree(self, triangles, probes=None):
        triangles = np.ascontiguousarray(triangles, dtype=np.float64)
        probes = np.ascontiguousarray(triangles[0, :1] if probes is None else probes, dtype=np.float64)
        return self.lib.motion_tree(triangles.ctypes.data_as(ct.POINTER(ct.c_double)), len(triangles),
                                    probes.ctypes.data_as(ct.POINTER(ct.c_double)), len(probes))


def component_probes(triangles):
    """One reference vertex per connected component of this closed housing or compound."""
    points, indices = np.unique(triangles.reshape(-1, 3), axis=0, return_inverse=True)
    links = list(range(len(points)))

    def root(p):
        while links[p] != p:
            links[p] = links[links[p]]
            p = links[p]
        return p

    for a, b, c in indices.reshape(-1, 3):
        ancestor = root(a)
        links[root(b)] = ancestor
        links[root(c)] = ancestor
    return points[sorted({root(i) for i in range(len(points))})]


def rotation(axis, degrees, pivot):
    a = np.asarray(axis, dtype=float)
    a /= np.linalg.norm(a)
    x, y, z = a
    k = np.array([[0, -z, y], [z, 0, -x], [-y, x, 0]])
    theta = math.radians(degrees)
    matrix = np.eye(4)
    matrix[:3, :3] += math.sin(theta) * k + (1 - math.cos(theta)) * (k @ k)
    matrix[:3, 3] = pivot - matrix[:3, :3] @ pivot
    return matrix


class Rig:
    def __init__(self, design, mesh):
        indices = np.array(mesh["indices"]).reshape(-1, 3)
        positions = np.array(mesh["positions"]) * 1000
        ids = np.array(mesh["triangleParts"])
        self.mesh = {part: positions[indices[ids == part]] for part in set(ids)}
        self.probes = {part: component_probes(triangles) for part, triangles in self.mesh.items()}
        self.pivots = {k: np.array(v) * 1000 for k, v in mesh["pivots"].items()}
        self.parent, self.owner = {}, {}
        for row in design["major_pivots"] + design["digit_pivots"]:
            bone, parent = row["bone"], row["parent"]
            self.parent[bone] = parent
            if bone.startswith("Left"):
                self.parent[bone.replace("Left", "Right")] = parent.replace("Left", "Right")
        for p in design["parts"]:
            if p["side"] == "pair":
                for side in ["Left", "Right"]:
                    self.owner[side.lower() + "_" + p["id"]] = p["bone"].replace("Left", side)
            else:
                self.owner[p["id"]] = p["bone"]

    def chain(self, part):
        chain, bone = [], self.owner[part]
        while bone != "root":
            chain.append(bone)
            bone = self.parent[bone]
        return chain

    def matrices(self, controls, t):
        local = {}
        for bone, axis, start, end in controls:
            m = rotation(axis, start + (end - start) * t, self.pivots[bone])
            local[bone] = local.get(bone, np.eye(4)) @ m
        world = {"root": np.eye(4)}

        def solve(bone):
            if bone not in world:
                ancestor = solve(self.parent[bone])
                world[bone] = ancestor @ local[bone] if bone in local else ancestor
            return world[bone]

        for bone in self.parent:
            solve(bone)
        return world

    def bound(self, part, controls, common):
        # Distal reach is bounded by the triangle inequality, even as the chain bends.
        chain = self.chain(part)
        radius = float(np.linalg.norm(self.mesh[part].reshape(-1, 3) - self.pivots[chain[0]], axis=1).max())
        speed = 0
        for i, bone in enumerate(chain):
            if i:
                radius += np.linalg.norm(self.pivots[chain[i-1]] - self.pivots[bone])
            if bone not in common:
                speed += radius * sum(math.radians(abs(end - start)) for b, _, start, end in controls if b == bone)
        return speed


def transform(mesh, matrix):
    return mesh @ matrix[:3, :3].T + matrix[:3, 3]


def body_pairs(pose):
    if pose["id"] == "knee":
        return [(c["part_ids"][0], c["part_ids"][1], c["min_mm"]) for c in pose["checks"][:2]]
    if pose["id"] in ["elbow", "ankle"]:
        checks = pose["checks"] if pose["id"] == "elbow" else pose["checks"][:1]
        return [(c["part_ids"][0], c["part_ids"][1], c["min_mm"]) for c in checks]
    if pose["id"] == "toe_off":
        rule = pose["checks"][-1]
        return [(rule["part_ids"][0], b, rule["min_mm"]) for b in rule["part_ids"][1:]]
    raise ValueError(pose["id"])


def digit_pairs(rig):
    digits = ["thumb", "index", "middle", "ring", "pinky"]
    links = [[n.removeprefix("left_") for n in rig.owner if n.startswith("left_" + d + "_") and n.endswith("_link")] for d in digits]
    pairs = []
    # Clearance of neighbouring links is checked too: only races and designed axle seating
    # faces are intentionally excluded. Probe palm surface against all fingers.
    all_links = list(itertools.chain.from_iterable(links))
    for a, b in itertools.combinations(all_links, 2):
        crossing = {a.split("_")[0], b.split("_")[0]} == {"index", "thumb"}
        pairs.append((a, b, .5 if crossing else 0))
    for palm in ("palm_dorsal_shell", "palm_carrier", "palm_liner"):
        pairs.extend((palm, link, 0) for link in all_links)
    return pairs


def sweep(rig, kernel, controls, pairs, step, side):
    named = [(side.lower() + "_" + a, side.lower() + "_" + b, lim) for a, b, lim in pairs]
    missing, valid = [], []
    for a, b, limit in named:
        absent = [s for s in (a, b) if s not in rig.mesh]
        if absent:
            missing.append(dict(pair=[a,b], status="unverified", missing=absent))
        else:
            valid.append((a,b,limit))
    values = [dict() for _ in valid]

    def evaluate(t, indices):
        ms = rig.matrices(controls, t)
        trees = {}
        try:
            def tree(part):
                if part not in trees:
                    matrix = ms[rig.owner[part]]
                    trees[part] = kernel.tree(transform(rig.mesh[part], matrix), transform(rig.probes[part], matrix))
                return trees[part]
            for i in indices:
                a,b,_ = valid[i]
                values[i][t] = kernel.lib.motion_gap(tree(a), tree(b))
        finally:
            for ptr in trees.values():
                kernel.lib.motion_free(ptr)

    # No interval advances any control more than the requested angle.
    extent = max(abs(b-a) for _,_,a,b in controls)
    steps = max(1, math.ceil(extent / step))
    grid = list(np.linspace(0.,1.,steps+1))
    if len(controls)==1 and controls[0][2]<0<controls[0][3]:
        grid = sorted(set(grid+[float(-controls[0][2]/(controls[0][3]-controls[0][2]))]))
    for t in grid:
        evaluate(t, range(len(valid)))
    results = []
    for i,(a,b,limit) in enumerate(valid):
        common = set(rig.chain(a)) & set(rig.chain(b))
        speed = rig.bound(a, controls, common) + rig.bound(b, controls, common)
        sample = values[i]
        # For zero-clearance diagnostic pairs, touching counts as interference.
        threshold = max(limit, 1e-6)
        pending = list(zip(grid,grid[1:])) if min(sample.values()) >= threshold else []
        unresolved, lower_bounds = [], []
        while pending:
            lo, hi = pending.pop()
            lower = max(0, (sample[lo]+sample[hi]-speed*(hi-lo))/2)
            if lower >= threshold:
                lower_bounds.append(lower)
            elif (hi-lo)*extent <= .03125:
                unresolved.append([lo,hi])
            else:
                mid = (lo+hi)/2
                evaluate(mid,[i])
                if sample[mid] < threshold:
                    break
                pending.extend([(lo,mid),(mid,hi)])
        t, gap = min(sample.items(), key=lambda kv: (kv[1],kv[0]))
        failed = sorted(s for s,d in sample.items() if d<threshold)
        status = "fail" if failed else "unverified" if unresolved else "pass"
        row = dict(pair=[a,b], minimum_required_mm=limit, sampled_min_mm=round(gap,5),
                   t_at_min=round(t,6), samples=len(sample), status=status)
        if len(controls)==1:
            _,_,start,end=controls[0]
            row["angle_at_min_deg"] = round(start+(end-start)*t,5)
            if failed:
                row["first_failing_sample_deg"] = round(start+(end-start)*failed[0],5)
        if status=="pass":
            row["swept_lower_bound_mm"]=round(min(lower_bounds),5)
        if unresolved:
            row["unresolved_intervals"]=len(unresolved)
        results.append(row)
    return results+missing


def pose_controls(pose, side, hand_angles):
    controls = pose["controls"]
    if hand_angles is not None and len(hand_angles) != len(controls):
        raise ValueError("Expected one terminal angle per blueprint control for " + pose["id"])
    out = []
    for i,c in enumerate(controls):
        start,end=c["angle_deg"]
        if hand_angles is not None:
            if not start <= hand_angles[i] <= end:
                raise ValueError("Hand angle outside blueprint window")
            start,end=0,hand_angles[i]
        axis=np.array(c["local_axis"], dtype=float)
        if side=="Right":
            axis *= [1,-1,-1]  # determinant factor for axial vectors under an X reflection
        out.append((c["bone"].replace("Left",side),axis,start,end))
    return out


def toe_fixture(rig, controls, side):
    # Inverse FK fixture holds the forefoot fixed in world: the hindfoot rotates about the toe axis.
    bone, axis, start, end = controls[0]
    pivot = rig.pivots[bone]
    heel = side.lower() + "_heel_pad"
    toes = [side.lower() + "_" + name for name in ("toe_medial_pad", "toe_lateral_pad")]
    absent = [part for part in [heel, *toes] if part not in rig.mesh]
    if absent:
        return dict(status="unverified", missing=absent)
    if any(rig.owner[part] != bone for part in toes):
        return dict(status="fail", reason="Toe pad is attached to a different owner")
    if rig.owner[heel] != rig.parent[bone]:
        return dict(status="fail", reason="Heel pad is detached from hindfoot")
    pads = {part: dict(min_y_mm=float("inf"), max_min_y_mm=-float("inf"), drift_mm=0.) for part in toes}
    for t in np.linspace(0, 1, math.ceil(abs(end-start)/2) + 1):
        frames = rig.matrices(controls, t)
        fixture = rotation(axis, -(start+(end-start)*t), pivot)
        for part in toes:
            moved = transform(rig.mesh[part], fixture @ frames[rig.owner[part]])
            minimum = float(moved[:, :, 1].min())
            drift = float(np.linalg.norm((moved-rig.mesh[part])[:, :, [0, 2]], axis=2).max())
            pad = pads[part]
            pad["min_y_mm"] = min(pad["min_y_mm"], minimum)
            pad["max_min_y_mm"] = max(pad["max_min_y_mm"], minimum)
            pad["drift_mm"] = max(pad["drift_mm"], drift)
    heel_lift = float(transform(rig.mesh[heel], fixture @ frames[rig.owner[heel]])[:, :, 1].min())
    passed = heel_lift >= 35 and all(-.2 <= pad["min_y_mm"] and pad["max_min_y_mm"] <= .5 and
                                     pad["drift_mm"] <= .5 for pad in pads.values())
    return dict(heel_min_y_mm=heel_lift, toe_pads=pads, status="pass" if passed else "fail")



def neutral(rig, pose):
    rows=[]
    for c in pose["checks"]:
        for name in c["part_ids"]:
            for part in ([name] if name=="crown_shell" else ["left_"+name,"right_"+name]):
                if part not in rig.mesh:
                    rows.append(dict(part=part, status="unverified"))
                    continue
                ys=rig.mesh[part][:,:,1]
                y=float(ys.max() if "target_mm" in c else ys.min())
                if "target_mm" in c:
                    passes=abs(y-c["target_mm"])<=c["tolerance_mm"]
                elif "interval_mm" in c:
                    lo, hi = c["interval_mm"]
                    passes = lo <= y <= hi
                else:
                    passes=y>=c["min_mm"]
                rows.append(dict(part=part,measured_y_mm=round(y,5),status="pass" if passes else "fail"))
    return rows


def knee_axis(rig,side):
    parts=[side.lower()+"_"+p for p in ["knee_spindle","knee_journal"]]
    if any(n not in rig.mesh for n in parts):
        return dict(status="unverified",missing=[n for n in parts if n not in rig.mesh])
    centers=[]
    spans=[]
    for p in parts:
        v=rig.mesh[p].reshape(-1,3)
        lo,hi=v.min(axis=0),v.max(axis=0)
        spans.append((lo[0],hi[0]))
        cap_centers=[]
        for x in [lo[0],hi[0]]:
            cap=v[np.abs(v[:,0]-x)<.01,1:]
            cap_centers.append((cap.min(axis=0)+cap.max(axis=0))*.5)
        centers.append(np.array(cap_centers))
    eccentricity=float(np.linalg.norm(centers[0]-centers[1],axis=1).max())
    pivot_error=max(float(np.linalg.norm(c-rig.pivots[side+"Leg"][None,1:],axis=1).max()) for c in centers)
    overlap=min(h for _,h in spans)-max(l for l,_ in spans)
    invariant=rig.owner[parts[0]]==rig.owner[parts[1]]
    ok=eccentricity<=.25 and pivot_error<=.25 and overlap>0
    return dict(status=("pass" if ok else "fail") if invariant else "unverified",parts=parts,
                eccentricity_mm=round(eccentricity,5),joint_axis_residual_mm=round(pivot_error,5),
                axial_overlap_mm=round(overlap,5),same_owner=invariant)


def ankle_seating(rig, side):
    """Intersect a transverse plane with the actual spindle and cheek, locate the bore around the axle."""
    spindle = side.lower() + "_ankle_spindle"
    pivot = rig.pivots[side + "Foot"]
    result = []

    def intersections(part, x):
        triangles = rig.mesh[part]
        other = np.roll(triangles, -1, axis=1)
        mask = (triangles[:, :, 0] < x) != (other[:, :, 0] < x)
        a, b = triangles[mask], other[mask]
        if not len(a):
            return np.empty((0, 2, 2))
        t = ((x - a[:, 0]) / (b[:, 0] - a[:, 0]))[:, None]
        return ((a + t * (b-a))[:, 1:] - pivot[1:]).reshape(-1, 2, 2)

    def inner_radius(segments, angle):
        direction = np.array([math.cos(angle), math.sin(angle)])
        axis = np.array([-direction[1], direction[0]])
        projections = segments @ axis
        hit = (projections[:, 0] > 0) != (projections[:, 1] > 0)
        u, v = projections[hit].T
        # The nearest positive crossing is the actual wall of the bore (or axle exterior).
        rays = segments[hit] @ direction
        radial = rays[:, 0] + (rays[:, 1] - rays[:, 0]) * u / (u-v)
        return float(radial[radial > 0].min()) if np.any(radial > 0) else None

    for suffix in ("medial", "lateral"):
        cheek = side.lower() + "_ankle_" + suffix + "_yoke"
        absent = [p for p in (spindle, cheek) if p not in rig.mesh]
        if absent:
            result.append(dict(status="unverified", missing=absent))
            continue
        ranges = [(rig.mesh[p][:, :, 0].min(), rig.mesh[p][:, :, 0].max()) for p in (spindle, cheek)]
        lo, hi = max(a for a, _ in ranges), min(b for _, b in ranges)
        if hi <= lo:
            result.append(dict(pair=[spindle, cheek], status="fail", reason="axle misses bearing along X"))
            continue
        sections = [intersections(p, (lo + hi) / 2) for p in (spindle, cheek)]
        clearances = []
        for i in range(64):
            angle = (i + .37) * 2 * math.pi / 64
            axle, bore = [inner_radius(s, angle) for s in sections]
            if axle is None or bore is None:
                break
            clearances.append(bore-axle)
        seated = len(clearances)==64 and min(clearances) >= .15
        result.append(dict(pair=[spindle, cheek], axial_overlap_mm=round(hi-lo,5),
                           neutral_radial_samples=len(clearances),
                           neutral_min_radial_gap_mm=round(min(clearances),5) if clearances else None,
                           status="pass" if seated else "fail"))
    return result


def digit_seating(rig, kernel, controls, step, side):
    """Check both adjoining housings reach each hinge and the transverse pin is seated.

    Shell-to-bearing seating is intentional. A gap greater than 0.01 mm is reported as a
    disconnection. The pin and race are rigidly attached to the same joint in this blueprint.
    Seating against the moving parent is sampled throughout the specified path.
    """
    races = sorted(name for name in rig.owner if name.startswith(side.lower() + "_")
                   and name.endswith("_race") and rig.owner[name].startswith(side + "Hand"))
    records = []
    checks = []
    for race in races:
        joint = rig.owner[race]
        parent = rig.parent[joint]
        base = race.removesuffix("_race")
        pin, link = base + "_pin", base + "_link"
        if parent == side + "Hand":
            housing = [side.lower() + "_" + name for name in ("palm_carrier", "palm_liner", "palm_dorsal_shell")]
            socket = side.lower() + "_thumb_saddle_socket"
            if joint.endswith("Thumb1") and socket in rig.mesh:
                housing.append(socket)
        else:
            housing = [part for part in rig.owner if part.endswith("_link") and rig.owner[part] == parent]
        missing = [name for name in [race, pin, link, *housing] if name not in rig.mesh]
        if missing or not housing:
            records.append(dict(joint=joint, status="unverified", missing=missing))
            continue
        if rig.owner[link] != joint or rig.owner[pin] != joint:
            records.append(dict(joint=joint, status="fail", reason="hinge components have inconsistent owners"))
            continue
        # Rims on the two X-normal end planes must stay concentric with the registered hinge.
        spans = []
        error = 0.
        for part in (pin, race):
            points = rig.mesh[part].reshape(-1, 3)
            lo, hi = points[:, 0].min(), points[:, 0].max()
            spans.append((lo, hi))
            for x in (lo, hi):
                cap = points[np.abs(points[:, 0] - x) < .001, 1:]
                center = .5 * (cap.min(axis=0) + cap.max(axis=0))
                error = max(error, float(np.linalg.norm(center - rig.pivots[joint][1:])))
        overlap = min(hi for _, hi in spans) - max(lo for lo, _ in spans)
        trees = [kernel.tree(rig.mesh[n], rig.probes[n]) for n in (race, pin, link)]
        try:
            radial = kernel.lib.motion_gap(trees[0], trees[1])
            attached = kernel.lib.motion_gap(trees[0], trees[2])
        finally:
            for tree in trees:
                kernel.lib.motion_free(tree)
        row = dict(joint=joint, race=race, pin=pin, child_shell=link, parent_housings=housing,
                   pin_to_race_mm=round(radial, 5), pin_axial_overlap_mm=round(overlap, 5),
                   hinge_axis_error_mm=round(error, 5), race_to_child_mm=round(attached, 5),
                   max_race_to_parent_mm=0., t_at_max=0., samples=0)
        # Designed radial fit is 0.15 mm. Allow 0.01 mm for polygonal cylinder facets.
        ok = abs(radial - .15) <= .01 and overlap > 0 and error <= .01 and attached <= .01
        row["status"] = "pass" if ok else "fail"
        checks.append((race, housing, row))
        records.append(row)

    extent = max(abs(end-start) for _, _, start, end in controls)
    for t in np.linspace(0, 1, 1 + max(1, math.ceil(extent / step))):
        matrices = rig.matrices(controls, t)
        trees = {}
        try:
            def tree(part):
                if part not in trees:
                    matrix = matrices[rig.owner[part]]
                    trees[part] = kernel.tree(transform(rig.mesh[part], matrix), transform(rig.probes[part], matrix))
                return trees[part]
            for race, housings, row in checks:
                nearest = math.inf
                for housing in housings:
                    nearest = min(nearest, kernel.lib.motion_gap(tree(race), tree(housing)))
                    if nearest == 0:
                        break
                if nearest > row["max_race_to_parent_mm"]:
                    row["max_race_to_parent_mm"] = nearest
                    row["t_at_max"] = round(t, 5)
                row["samples"] += 1
                if nearest > .01:
                    row["status"] = "fail"
        finally:
            for ptr in trees.values():
                kernel.lib.motion_free(ptr)
    for row in records:
        if "max_race_to_parent_mm" in row:
            row["max_race_to_parent_mm"] = round(row["max_race_to_parent_mm"], 5)
    return records


def evaluate_pose(rig, kernel, pose, step, angles):
    label = pose["id"]
    if label == "neutral":
        return neutral(rig, pose)
    hand = label in ("pinch", "grasp")
    record = {}
    if hand:
        pairs = digit_pairs(rig)
        if angles is None:
            record["status"] = "unverified"
            record["reason"] = "Run check_botconcept_hand.py and supply its solved --hand-angles file"
            return record
        record["terminal_angles_deg"] = angles
        record["hand_contact_scope"] = "External shell sweep. The hand fixture measures the pad and prop contacts."
        record["digit_seating_scope"] = (
            "Pin and race retain one rigid owner. The seating probe measures the actual race against its "
            "own link and the adjacent parent housing on both sides at every reported sample, with no "
            "control advancing more than the recorded max_step_deg. A gap above 0.01 mm fails seating.")
    else:
        pairs = body_pairs(pose)
    if label == "ankle":
        check = pose["checks"][1]
        axle, *cheeks = check["part_ids"]
        pairs += [(axle, cheek, check["min_mm"]) for cheek in cheeks]

    for side in ("Left", "Right"):
        controls = pose_controls(pose, side, angles)
        rows = sweep(rig, kernel, controls, pairs, step, side)
        record[side] = rows
        if hand:
            record[side + "_digit_seating"] = digit_seating(rig, kernel, controls, step, side)
        if label == "toe_off":
            record[side + "_floor"] = toe_fixture(rig, controls, side)
        if label == "knee":
            record[side + "_axis"] = knee_axis(rig, side)
        if label == "ankle":
            record[side + "_seating"] = ankle_seating(rig, side)
        for row in rows:
            if row["status"] != "pass":
                print(row["status"], *row["pair"], row.get("sampled_min_mm", "missing"), "mm",
                      "at t =", row.get("t_at_min", "unknown"))
        passed = sum(row["status"] == "pass" for row in rows)
        print(f"{label} {side}: {passed}/{len(rows)} shell pairs pass", flush=True)
    return record


def statuses(obj):
    if isinstance(obj, dict):
        if "status" in obj:
            yield obj["status"]
        for value in obj.values():
            yield from statuses(value)
    elif isinstance(obj, list):
        for item in obj:
            yield from statuses(item)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mesh", required=True, type=Path)
    parser.add_argument("--blueprint", type=Path, default=DEFAULT_BLUEPRINT)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--poses", nargs="+", default=["neutral", "elbow", "knee", "ankle", "toe_off", "pinch", "grasp"])
    parser.add_argument("--hand-angles", type=Path,
                        help="Solved angles in blueprint control order; defaults to hand-poses.json beside the blueprint")
    parser.add_argument("--step", type=float, default=2, help="Maximum starting angular step in degrees, up to 2")
    parser.add_argument("--require-pass", action="store_true")
    args = parser.parse_args()
    if not 0 < args.step <= 2:
        parser.error("step must be in (0, 2] degrees")
    design = json.loads(args.blueprint.read_text())
    mesh_bytes = args.mesh.read_bytes()
    rig = Rig(design, json.loads(mesh_bytes))
    if not 1799 <= np.max(rig.mesh["crown_shell"][:, :, 1]) <= 1801:
        parser.error("expected a nominal-height neutral mesh in metres")
    pose_defs = {pose["id"]: pose for pose in design["pose_plan"]["poses"]}
    unknown = set(args.poses) - pose_defs.keys()
    if unknown:
        parser.error("unknown pose: " + ", ".join(sorted(unknown)))
    angle_file = args.hand_angles or args.blueprint.with_name("hand-poses.json")
    hand_angles = json.loads(angle_file.read_text()) if args.hand_angles or angle_file.exists() else {}
    result = dict(units="mm, degrees", mesh=str(args.mesh), mesh_sha256=hashlib.sha256(mesh_bytes).hexdigest(),
                  blueprint=str(args.blueprint), hand_angles_file=str(angle_file) if hand_angles else None,
                  max_step_deg=args.step, poses={}, method=(
                      "Rigid blueprint FK on the cooked neutral triangles. Triangle BVH intersection and minimum "
                      "feature distance, with winding per closed component for containment. A pass bounds every "
                      "interval using vertex speed. Failed rows record observed motion. Intervals that reach the "
                      "refinement limit are unverified. Coverage is restricted to the named fixtures and pairs."))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as scratch:
        kernel = SurfaceKernel(scratch)
        for label in args.poses:
            result["poses"][label] = evaluate_pose(rig, kernel, pose_defs[label], args.step, hand_angles.get(label))
    args.out.write_text(json.dumps(result, indent=2) + "\n")
    return int(args.require_pass and any(s != "pass" for s in statuses(result)))


if __name__ == "__main__":
    raise SystemExit(main())
