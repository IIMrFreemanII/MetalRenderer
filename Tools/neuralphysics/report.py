"""The explosion suite's report: `python report.py <suite dir>` merges the shards' JSON (`<dir>/<set>/*.json`, written
by suite.py, fetched from `/vol/suites/<run>` on Modal) into `<dir>/report.md` and `<dir>/suite.json`, and prints it.

Standard library only (the Poisson intervals by bisection on the CDF, the rate tests by the exact binomial).

Per set: explosions / rollouts and the solver's own breaks / piles with exact 95% Poisson (Garwood) intervals, the errors
(mean, median, p90 over piles, rollout 0), the chaos floor (usual, far: the first 16 piles, which the Mac averaged, and
all), per-kind tables (mixed, heldOut), the rest test and the throughput. For usual and far, a history block against
what the Mac measured of rest-a: errors within 10% (and 0.0005, the Mac's printing), rates by a two-sided conditional
binomial test (p >= 0.05).
"""
from __future__ import annotations

import json
import math
import sys
from pathlib import Path

SET_ORDER = ("usual", "far", "mixed", "heldOut", "big", "blasts")
KIND_NAMES = ("box", "sphere", "cylinder", "capsule", "cone", "torus", "cell", "volume", "held-out cell",
              "held-out volume")

# What the Mac measured (rest-a; plan neural-p2.md "What the Mac measured"): position error / radius at 1 and 10 steps,
# the chaos floor, explosions (events, rollouts); N0's port-floor breaks (piles).
MAC = {
    "usual": {"errors": (0.041, 0.495), "chaos": (0.008, 0.302), "explosions": (3, 400)},
    "far": {"errors": (0.048, 0.619), "chaos": (0.007, 0.301), "explosions": (3, 80)},
}
N0_BREAKS = {"usual": (3, 100), "far": (0, 20), "mixed": (3, 500)}
HISTORY_HORIZONS = (1, 10)
TOLERANCE, ROUNDING = 0.10, 0.0005
FIRST_PILES = 16   # the piles the Mac averaged the chaos floor over


# ---------------------------------------------------------------------------------------------- statistics

def _poisson_cdf(k, lam):
    """P(X <= k) for X ~ Poisson(lam)."""
    if lam <= 0:
        return 1.0
    return min(1.0, sum(math.exp(-lam + i * math.log(lam) - math.lgamma(i + 1)) for i in range(k + 1)))


def _bisect(f, lo, hi):
    """The root of a decreasing f on [lo, hi] (f(lo) > 0 > f(hi))."""
    for _ in range(200):
        mid = 0.5 * (lo + hi)
        if f(mid) > 0:
            lo = mid
        else:
            hi = mid
    return 0.5 * (lo + hi)


def poisson_interval(x, n=1, level=0.95):
    """The exact (Garwood) confidence interval of a Poisson rate from `x` events over `n` units: (lo, hi) per unit.
    upper: the mean at which P(X <= x) falls to (1 - level) / 2; lower: at which P(X >= x) rises to it."""
    a = (1 - level) / 2
    top = x + 10 * math.sqrt(x + 1) + 20
    hi = _bisect(lambda lam: _poisson_cdf(x, lam) - a, 0.0, top)
    lo = 0.0 if x == 0 else _bisect(lambda lam: a - (1 - _poisson_cdf(x - 1, lam)), 0.0, float(x) + 1)
    return lo / n, hi / n


def rates_p(n1, N1, n2, N2):
    """The two-sided exact p of "both counts are of one rate": given n1 + n2 events, n1 ~ Binomial(n1 + n2,
    N1 / (N1 + N2)); the sum of the probabilities no larger than the observed one."""
    m = n1 + n2
    if m == 0:
        return 1.0
    p = N1 / (N1 + N2)

    def pmf(k):
        if p <= 0 or p >= 1:
            return 1.0 if k == (0 if p <= 0 else m) else 0.0
        return math.exp(math.log(math.comb(m, k)) + k * math.log(p) + (m - k) * math.log(1 - p))

    seen = pmf(n1)
    return min(1.0, sum(q for q in (pmf(k) for k in range(m + 1)) if q <= seen * (1 + 1e-7)))


def percentile(values, q):
    """numpy's linear percentile (q in 0..100) of a list."""
    v = sorted(values)
    if not v:
        return math.nan
    pos = (len(v) - 1) * q / 100
    lo = math.floor(pos)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (pos - lo)


def mean(values):
    return sum(values) / len(values) if values else math.nan


def stats(values):
    v = [x for x in values if x is not None and math.isfinite(x)]
    return {"n": len(v), "mean": mean(v), "median": percentile(v, 50), "p90": percentile(v, 90)}


# ---------------------------------------------------------------------------------------------- loading and merging

def load(folder):
    """({set: [shard results, in shard order]}, the rest test's result or None)."""
    folder = Path(folder).expanduser()
    sets = {}
    for name in SET_ORDER:
        files = sorted((folder / name).glob("*.json"))
        if files:
            sets[name] = [json.loads(f.read_text()) for f in files]
    rest = folder / "rest.json"
    return sets, (json.loads(rest.read_text()) if rest.exists() else None)


def summarise(name, results):
    """One set's merged numbers (plain types: they go to suite.json)."""
    horizons = results[0]["horizons"]
    H = len(horizons)
    piles = [p for r in results for p in r["piles"]]
    rollouts = [x for r in results for x in r["rollouts"]]
    exploded = [x for x in rollouts if x["exploded_row"] is not None]
    broken_piles = {(x["seed"]) for x in exploded}
    port = [p for p in piles if p["port_breaks"]]
    port_seeds = {p["seed"] for p in port}
    clean = [x for x in rollouts if x["seed"] not in port_seeds]
    s = {
        "set": name, "piles": len(piles), "rollouts": len(rollouts), "horizons": horizons, "start": results[0]["start"],
        "steps": results[0]["steps"], "nudges": results[0]["nudges"], "weights": results[0]["weights"],
        "gpu": next((r["gpu"] for r in results if r.get("gpu")), None), "shards": len(results),
        "explosions": {"count": len(exploded), "of": len(rollouts), "piles": len(broken_piles),
                       "interval": poisson_interval(len(exploded), max(len(rollouts), 1)),
                       "count_clean": sum(1 for x in clean if x["exploded_row"] is not None), "of_clean": len(clean),
                       "rows": sorted(x["exploded_row"] for x in exploded)},
        "port_breaks": {"count": len(port), "of": len(piles), "interval": poisson_interval(len(port), max(len(piles), 1)),
                        "seeds": sorted(port_seeds)},
        "errors": {"position": [stats([p["pos"][h] for p in piles]) for h in range(H)],
                   "rotation": [stats([p["rot"][h] for p in piles]) for h in range(H)]},
    }
    if piles and "chaos_pos" in piles[0]:
        s["chaos"] = {}
        for label, group in (("first16", piles[:FIRST_PILES]), ("all", piles)):
            s["chaos"][label] = {"position": [stats([p["chaos_pos"][h] for p in group])["mean"] for h in range(H)],
                                 "rotation": [stats([p["chaos_rot"][h] for p in group])["mean"] for h in range(H)],
                                 "piles": len(group)}
    kinds = {key: [[sum(r["kinds"][key][h][k] for r in results) for k in range(len(KIND_NAMES))] for h in range(H)]
             for key in ("pos", "rot", "count")}
    if any(c for row in kinds["count"] for c in row):
        s["kinds"] = {"position": [[a / c if c else None for a, c in zip(pa, ca)]
                                   for pa, ca in zip(kinds["pos"], kinds["count"])],
                      "rotation": [[a / c if c else None for a, c in zip(ra, ca)]
                                   for ra, ca in zip(kinds["rot"], kinds["count"])],
                      "count": kinds["count"],
                      "exploded": [sum(1 for x in exploded if x["kinds_broken"] >> k & 1) for k in range(len(KIND_NAMES))]}
    t = {key: sum(r["timing"][key] for r in results) for key in results[0]["timing"]}
    s["timing"] = {**t, "truth_mbs": t["truth_body_steps"] / 1e6 / max(t["truth_s"], 1e-9),
                   "network_mbs": t["network_body_steps"] / 1e6 / max(t["network_s"], 1e-9)}
    return s


def within(ours, theirs):
    return abs(ours - theirs) <= TOLERANCE * theirs + ROUNDING


def history(name, s):
    """[(label, ours text, the Mac's text, passed or None)] for usual and far (and mixed's port breaks)."""
    rows = []
    mac = MAC.get(name)
    if mac:
        for i, h in enumerate(HISTORY_HORIZONS):
            if h in s["horizons"]:
                ours = s["errors"]["position"][s["horizons"].index(h)]["mean"]
                rows.append((f"position error / radius, {h} steps", f"{ours:.3f}", f"{mac['errors'][i]:.3f}",
                             within(ours, mac["errors"][i])))
        if "chaos" in s:
            for i, h in enumerate(HISTORY_HORIZONS):
                if h in s["horizons"]:
                    ours = s["chaos"]["first16"]["position"][s["horizons"].index(h)]
                    rows.append((f"chaos floor, {h} steps (first {s['chaos']['first16']['piles']} piles)", f"{ours:.3f}",
                                 f"{mac['chaos'][i]:.3f}", within(ours, mac["chaos"][i])))
        n2, N2 = mac["explosions"]
        e = s["explosions"]
        p = rates_p(e["count"], e["of"], n2, N2)
        rows.append(("explosions", f"{e['count']}/{e['of']}", f"{n2}/{N2} (p = {p:.2f})", p >= 0.05))
    if name in N0_BREAKS:
        n2, N2 = N0_BREAKS[name]
        b = s["port_breaks"]
        p = rates_p(b["count"], b["of"], n2, N2)
        rows.append(("the port's own breaks", f"{b['count']}/{b['of']}", f"{n2}/{N2} (p = {p:.2f})", p >= 0.05))
    return rows


# ---------------------------------------------------------------------------------------------- the report

def _pct(x):
    return f"{100 * x:.2f}%"


def _interval(x, n):
    lo, hi = poisson_interval(x, n)
    hi = min(hi, 1.0)   # (a rate of a few events in a few units: shown as a share)
    return f"{x}/{n} = {_pct(x / n if n else 0)} (95%: {_pct(lo)} to {_pct(hi)})"


def _f(x, digits=3):
    return "-" if x is None or not math.isfinite(x) else f"{x:.{digits}f}"


def render(sets, rest):
    out = ["# The explosion suite", ""]
    summary, checks = {}, []
    for name in SET_ORDER:
        if name not in sets:
            continue
        s = summarise(name, sets[name])
        summary[name] = s
        e, b = s["explosions"], s["port_breaks"]
        out += [f"## {name}", "",
                f"{s['piles']} piles x {s['nudges']} rollouts, {s['steps']} steps from row {s['start']}, {s['shards']} shards"
                f"{', ' + s['gpu'] if s['gpu'] else ''}; weights `{s['weights']}`", "",
                f"- explosions: {_interval(e['count'], e['of'])}, in {e['piles']} piles"
                + (f"; of the piles without a port break: {e['count_clean']}/{e['of_clean']}" if b["count"] else ""),
                f"- the port's own breaks: {_interval(b['count'], b['of'])}"
                + (f" (seeds {', '.join(map(str, b['seeds']))})" if b["seeds"] else ""), ""]
        if e["rows"]:
            out += [f"  explosion rows: {', '.join(map(str, e['rows'][:40]))}{' ...' if len(e['rows']) > 40 else ''}", ""]
        out += ["| steps | position / radius mean | median | p90 | rotation (deg) mean | median | p90 |",
                "|---:|---:|---:|---:|---:|---:|---:|"]
        for i, h in enumerate(s["horizons"]):
            p, r = s["errors"]["position"][i], s["errors"]["rotation"][i]
            out.append(f"| {h} | {_f(p['mean'])} | {_f(p['median'])} | {_f(p['p90'])} | {_f(r['mean'], 2)} | "
                       f"{_f(r['median'], 2)} | {_f(r['p90'], 2)} |")
        out.append("")
        if "chaos" in s:
            out += ["Chaos floor (the truth nudged 0.1 mm against the truth), mean over piles:", "",
                    "| steps | position (first 16) | position (all) | rotation (first 16) | rotation (all) |",
                    "|---:|---:|---:|---:|---:|"]
            for i, h in enumerate(s["horizons"]):
                c1, ca = s["chaos"]["first16"], s["chaos"]["all"]
                out.append(f"| {h} | {_f(c1['position'][i])} | {_f(ca['position'][i])} | {_f(c1['rotation'][i], 2)} | "
                           f"{_f(ca['rotation'][i], 2)} |")
            out.append("")
        if "kinds" in s:
            k = s["kinds"]
            out += ["Per body kind (rollout 0; mean over its bodies enabled in the truth), position / radius at each horizon, "
                    "then rotation (deg), bodies at the last horizon, rollouts with a body of the kind breaking:", "",
                    "| kind | " + " | ".join(f"pos {h}" for h in s["horizons"]) + " | "
                    + " | ".join(f"rot {h}" for h in s["horizons"]) + " | bodies | exploded |",
                    "|---|" + "---:|" * (2 * len(s["horizons"]) + 2)]
            for j, kn in enumerate(KIND_NAMES):
                if not k["count"][-1][j]:
                    continue
                out.append(f"| {kn} | " + " | ".join(_f(k["position"][i][j]) for i in range(len(s["horizons"]))) + " | "
                           + " | ".join(_f(k["rotation"][i][j], 2) for i in range(len(s["horizons"]))) + f" | "
                           f"{int(k['count'][-1][j])} | {k['exploded'][j]} |")
            out.append("")
        t = s["timing"]
        out += [f"Throughput: truth {t['truth_mbs']:.2f} M body-steps/s ({t['truth_body_steps'] / 1e6:.1f} M in "
                f"{t['truth_s']:.0f} s), network {t['network_mbs']:.2f} M body-steps/s ({t['network_body_steps'] / 1e6:.1f} M "
                f"in {t['network_s']:.0f} s), build {t['build_s']:.0f} s (summed over shards).", ""]
        rows = history(name, s)
        if rows:
            out += ["History (the Mac's rest-a; errors within 10% + 0.0005, rates p >= 0.05):", "",
                    "| check | here | the Mac | |", "|---|---:|---:|---|"]
            for label, ours, theirs, ok in rows:
                out.append(f"| {label} | {ours} | {theirs} | {'PASS' if ok else 'FAIL'} |")
                checks.append({"set": name, "check": label, "ours": ours, "theirs": theirs, "pass": bool(ok)})
            out.append("")
    if rest:
        r = rest["result"]
        out += ["## rest test", "",
                f"{r['episodes']} episodes ({r['skipped']} skipped), {r['bodies']} bodies, {r['steps']} steps: mean speed "
                f"{r['meanSpeed']:.1f} mm/s, first {r['firstSpeed']:.1f}, late {r['lateSpeed']:.1f}; fast share "
                f"{_pct(r['fastShare'])}, turning {_pct(r['turningShare'])}; asleep at "
                f"{', '.join(f'{_pct(a)}' for a in r['asleep'])} (each second); drift {r['drift']:.1f} mm, max "
                f"{r['maxDrift']:.1f} mm ({rest['seconds']:.0f} s)", ""]
    if checks:
        out += ["## Checks", ""] + [f"- {'PASS' if c['pass'] else 'FAIL'}: {c['set']}: {c['check']}: {c['ours']} against "
                                    f"{c['theirs']}" for c in checks] + [""]
    return "\n".join(out), {"sets": summary, "rest": rest, "checks": checks}


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 1:
        raise SystemExit("usage: python report.py <suite dir>")
    folder = Path(argv[0]).expanduser()
    sets, rest = load(folder)
    if not sets and not rest:
        raise SystemExit(f"no shard files in {folder}")
    text, data = render(sets, rest)
    (folder / "report.md").write_text(text)
    (folder / "suite.json").write_text(json.dumps(data, indent=1))
    print(text)


if __name__ == "__main__":
    main()
