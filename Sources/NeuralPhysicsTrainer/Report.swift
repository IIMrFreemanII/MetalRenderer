import Foundation

/// What `eval` finds, as `eval.json` keeps it and `report.md` shows it.

/// The mean, median and 90th percentile of per-episode values (non-finite ones counted apart, left out of these).
struct Stat: Codable {
    var mean = 0.0
    var median = 0.0
    var p90 = 0.0
    var count = 0
    var nonFinite = 0

    init() {}

    init(_ values: [Double]) {
        let finite = values.filter { $0.isFinite }.sorted()
        nonFinite = values.count - finite.count
        count = finite.count
        guard !finite.isEmpty else { return }
        mean = finite.reduce(0, +) / Double(finite.count)
        median = finite.count % 2 == 1 ? finite[finite.count / 2] : 0.5 * (finite[finite.count / 2 - 1] + finite[finite.count / 2])
        p90 = finite[min(finite.count - 1, Int((0.9 * Double(finite.count - 1)).rounded(.up)))]
    }
}

struct PenetrationReport: Codable {
    /// mm: the mean over episodes of the mean over rows of each row's deepest overlap, and the deepest of all.
    var rolloutMean = 0.0
    var rolloutMax = 0.0
    /// The dataset's own contacts (nil when the episodes have none prepared).
    var realMean: Double?
    var realMax: Double?
}

struct JitterReport: Codable {
    /// Body-rows asleep in the real episode.
    var bodyRows = 0
    /// Their mean step speed in the rollout, mm/s.
    var meanSpeed = 0.0
    /// The share of them asleep in the rollout world too.
    var asleepShare = 0.0
}

struct RolloutReport: Codable {
    var startRow = 0
    var steps = 0
    var horizons: [Int] = []
    /// Per horizon: position error / radius, and rotation error in degrees.
    var position: [Stat] = []
    var rotation: [Stat] = []
    /// The same errors of the real solver against itself, its bodies nudged 0.1 mm at the start (the chaos floor; empty when not run).
    var chaosPosition: [Stat] = []
    var chaosRotation: [Stat] = []
    /// Per kg, rollout less real: at the end, and the largest over the run.
    var energyEnd = Stat()
    var energyMax = Stat()
    /// Episodes whose rollout energy rises above its row-0 value by more than 5% of the real drop (of those that drop).
    var risingShare = 0.0
    var penetration = PenetrationReport()
    var jitter: JitterReport?
    /// The last row's chamfer distance of the body centres / mean radius.
    var chamfer = Stat()
    var explosionShare = 0.0
    var firstExplosionMedian: Int?
    var firstExplosionEarliest: Int?
}

/// Seconds per step from `Rollout.timing`, in ms.
struct CostReport: Codable {
    var calls = 0
    var graphsPerCall = 0.0
    var msPerCall = 0.0
    /// Per world-step (one world's step): its physics, features, network (a call's cost shared over its worlds) and
    /// integration, and their total.
    var physics = 0.0
    var features = 0.0
    var network = 0.0
    var integrate = 0.0
    var total = 0.0
}

struct SolverCost: Codable {
    var episodes = 0
    var steps = 0
    var meanBodies = 0.0
    var msPerStep = 0.0
}

/// The same network call repeated on one batch.
struct NetworkCheck: Codable {
    var calls = 0
    var outputs = 0
    var identical = true
    var maxDifference = 0.0
}

/// The same tracks stepped twice, with fresh worlds.
struct PoseCheck: Codable {
    var tracks = 0
    var steps = 0
    var identical = true
    var maxPositionDifference = 0.0
    var maxRotationDifference = 0.0
}

struct DeterminismReport: Codable {
    /// The network alone, on the default device (the GPU) and on the CPU.
    var network = NetworkCheck()
    var networkCPU: NetworkCheck?
    /// The physics alone: stepped by the true motion instead of the network.
    var physics = PoseCheck()
    /// The whole rollout.
    var whole = PoseCheck()
}

/// The rollouts' summaries over the episodes of one kind (with a grab, with shots or blasts, with neither); no chaos
/// floor and no jitter.
struct GroupReport: Codable {
    var name = ""
    var episodes = 0
    var fromStart = RolloutReport()
    var fromMiddle = RolloutReport()
    /// While a grab holds, from row 0: the held point's mean distance from the target (m), the rollout's and the
    /// solver's (nil without a grab).
    var grabGap: Double?
    var realGrabGap: Double?
}

struct SetReport: Codable {
    var episodes = 0
    var meanBodies = 0.0
    var fromStart = RolloutReport()
    var fromMiddle = RolloutReport()
    var batched = CostReport()
    /// Present when some episode has a grab, shots or blasts (older files lack it).
    var groups: [GroupReport]?
}

struct EvalReport: Codable {
    var run = ""
    var step = 0
    var kind = ""
    var date = ""
    var data = ""
    var batch = 0
    /// "usual" and "far".
    var sets: [String: SetReport] = [:]
    /// One track alone (its world's first 120 steps of an episode).
    var single = CostReport()
    var solver = SolverCost()
    var determinism = DeterminismReport()
    /// The rest test (RestTest.swift) on the usual test episodes: the network's and the solver's (older files lack them).
    var rest: RestResult?
    var restSolver: RestResult?

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return try encoder.encode(self)
    }

    func markdown() -> String {
        var out = "# Evaluation of \(run)\n\n"
        out += "- run \(run), step \(step), network \(kind)\n- dataset \(data)\n- \(date)\n"
        let names = ["usual", "far"].filter { sets[$0] != nil }
        for n in names { out += "- \(n): \(sets[n]!.episodes) episodes, \(String(format: "%.1f", sets[n]!.meanBodies)) bodies on average\n" }
        out += "\nEvery number is per episode first (the mean over its enabled bodies), then the mean, median and 90th percentile over episodes.\n"

        func f(_ x: Double, _ d: Int = 3) -> String { x.isFinite ? String(format: "%.\(d)f", x) : "nan" }
        func stats(_ s: Stat, _ d: Int) -> [String] { s.count == 0 ? ["-", "-", "-"] : [f(s.mean, d), f(s.median, d), f(s.p90, d)] }
        /// A table: the rows' labels and, per set, their cells; `columns` name a set's cells.
        func table(_ corner: String, _ columns: [String], _ rows: [(String, [String: [String]])]) -> String {
            var t = "| \(corner) | " + names.flatMap { n in columns.map { "\(n) \($0)" } }.joined(separator: " | ") + " |\n"
            t += "|---|" + names.flatMap { _ in columns.map { _ in "---:" } }.joined(separator: "|") + "|\n"
            for (label, cells) in rows {
                t += "| \(label) | " + names.flatMap { cells[$0] ?? columns.map { _ in "-" } }.joined(separator: " | ") + " |\n"
            }
            return t + "\n"
        }
        func rollouts(_ title: String, _ pick: (SetReport) -> RolloutReport) {
            let reports = names.map { (name: $0, r: pick(sets[$0]!)) }
            guard let first = reports.first?.r else { return }
            out += "\n## \(title)\n\n"
            out += "From row \(first.startRow) for \(first.steps) steps.\n\n"
            let horizons = reports.flatMap(\.r.horizons).reduce(into: [Int]()) { if !$0.contains($1) { $0.append($1) } }.sorted()
            func horizonRows(_ value: (RolloutReport, Int) -> Stat, _ chaos: (RolloutReport) -> [Stat], _ d: Int) -> [(String, [String: [String]])] {
                var rows = horizons.map { h in
                    ("\(h)", Dictionary(uniqueKeysWithValues: reports.map { r in
                        (r.name, r.r.horizons.firstIndex(of: h).map { stats(value(r.r, $0), d) } ?? ["-", "-", "-"])
                    }))
                }
                if reports.contains(where: { !chaos($0.r).isEmpty }) {
                    // (one row per horizon: the real solver against itself, its bodies nudged 0.1 mm)
                    rows += horizons.map { h in
                        ("solver, nudged 0.1 mm, \(h)", Dictionary(uniqueKeysWithValues: reports.map { r in
                            let c = chaos(r.r)
                            return (r.name, r.r.horizons.firstIndex(of: h).flatMap { $0 < c.count ? stats(c[$0], d) : nil } ?? ["-", "-", "-"])
                        }))
                    }
                }
                return rows
            }
            out += "### Position error / radius, by horizon (steps)\n\n"
            out += table("horizon", ["mean", "median", "p90"], horizonRows({ $0.position[$1] }, { $0.chaosPosition }, 3))
            out += "### Rotation error (degrees), by horizon (steps)\n\n"
            out += table("horizon", ["mean", "median", "p90"], horizonRows({ $0.rotation[$1] }, { $0.chaosRotation }, 2))
            out += "### Energy per kg (J/kg), rollout less real\n\n"
            let energy = [("at the end", { (r: RolloutReport) in stats(r.energyEnd, 3) }), ("largest over the run", { stats($0.energyMax, 3) })]
            out += table("", ["mean", "median", "p90"], energy.map { e in (e.0, Dictionary(uniqueKeysWithValues: reports.map { ($0.name, e.1($0.r)) })) })
            out += table("", ["share"], [("episodes whose rollout energy rises above its start by more than 5% of the real drop",
                                         Dictionary(uniqueKeysWithValues: reports.map { ($0.name, [f(100 * $0.r.risingShare, 1) + " %"]) }))])
            out += "### Penetration (mm), the deepest overlap per row\n\n"
            func mm(_ x: Double?) -> String { x.map { f($0, 2) } ?? "n/a" }
            out += table("", ["rollout", "real"], [
                ("mean of the per-row maxima", Dictionary(uniqueKeysWithValues: reports.map { ($0.name, [mm($0.r.penetration.rolloutMean), mm($0.r.penetration.realMean)]) })),
                ("overall max", Dictionary(uniqueKeysWithValues: reports.map { ($0.name, [mm($0.r.penetration.rolloutMax), mm($0.r.penetration.realMax)]) }))
            ])
            if reports.contains(where: { $0.r.jitter != nil }) {
                out += "### Rest jitter: bodies asleep in the real row\n\n"
                func jitter(_ pick: (JitterReport) -> String) -> [String: [String]] {
                    Dictionary(uniqueKeysWithValues: reports.map { ($0.name, [$0.r.jitter.map(pick) ?? "-"]) })
                }
                out += table("", [""], [("body-rows", jitter { "\($0.bodyRows)" }),
                                        ("mean step speed (mm/s)", jitter { f($0.meanSpeed, 2) }),
                                        ("asleep in the rollout too", jitter { f(100 * $0.asleepShare, 1) + " %" })])
            }
            out += "### Chamfer distance of the last row / mean radius\n\n"
            out += table("", ["mean", "median", "p90"], [("", Dictionary(uniqueKeysWithValues: reports.map { ($0.name, stats($0.r.chamfer, 3)) }))])
            out += "### Explosions\n\n"
            func row(_ pick: (RolloutReport) -> String) -> [String: [String]] { Dictionary(uniqueKeysWithValues: reports.map { ($0.name, [pick($0.r)]) }) }
            out += table("", [""], [("share of episodes", row { f(100 * $0.explosionShare, 1) + " %" }),
                                    ("first row, median", row { $0.firstExplosionMedian.map(String.init) ?? "-" }),
                                    ("first row, earliest", row { $0.firstExplosionEarliest.map(String.init) ?? "-" })])
        }
        rollouts("Rollout (a): from row 0") { $0.fromStart }
        rollouts("Rollout (b): from row 300") { $0.fromMiddle }

        let grouped = names.filter { sets[$0]!.groups != nil }
        if !grouped.isEmpty {
            out += "\n## By what the episode has\n\n"
            out += "Episodes with a grab, with shots or blasts, and with neither (one with both is in both of the first two); mean errors from row 0 "
            out += "(position as error / radius, rotation in degrees), explosions as the share of episodes. No chaos floor per group.\n\n"
            for n in grouped {
                let groups = sets[n]!.groups!
                out += "### \(n)\n\n"
                out += "| | " + groups.map(\.name).joined(separator: " | ") + " |\n|---|" + groups.map { _ in "---:|" }.joined() + "\n"
                func row(_ label: String, _ cell: (GroupReport) -> String) { out += "| \(label) | " + groups.map(cell).joined(separator: " | ") + " |\n" }
                row("episodes") { "\($0.episodes)" }
                for h in [1, 10, 60, 300] {
                    row("position at \(h)") { g in g.fromStart.horizons.firstIndex(of: h).map { f(g.fromStart.position[$0].mean, 3) } ?? "-" }
                }
                for h in [1, 10, 60, 300] {
                    row("rotation at \(h)") { g in g.fromStart.horizons.firstIndex(of: h).map { f(g.fromStart.rotation[$0].mean, 2) } ?? "-" }
                }
                row("explosions") { f(100 * $0.fromStart.explosionShare, 1) + " %" }
                row("held point to target, mm (solver)") { g in
                    g.grabGap.map { f(1000 * $0, 1) + " (" + f(1000 * (g.realGrabGap ?? .nan), 1) + ")" } ?? "-"
                }
                out += "\n"
            }
        }

        out += "\n## Cost\n\n"
        out += "ms per world-step (one world's step) in lockstep batches of \(batch) tracks; the network's call is shared over its worlds.\n\n"
        let cost: [(String, (CostReport) -> String)] = [
            ("calls", { "\($0.calls)" }), ("worlds per call", { f($0.graphsPerCall, 1) }), ("ms per network call", { f($0.msPerCall, 2) }),
            ("physics", { f($0.physics, 3) }), ("features", { f($0.features, 3) }), ("network", { f($0.network, 3) }),
            ("integrate", { f($0.integrate, 3) }), ("total", { f($0.total, 3) })
        ]
        out += table("", [""], cost.map { c in (c.0, Dictionary(uniqueKeysWithValues: names.map { ($0, [c.1(sets[$0]!.batched)]) })) })
        out += "One track alone (\(single.calls) steps): physics \(f(single.physics, 3)), features \(f(single.features, 3)), network \(f(single.network, 3)), "
        out += "integrate \(f(single.integrate, 3)), total \(f(single.total, 3)) ms per step.\n\n"
        out += "The solver on the same kind of piles: \(f(solver.msPerStep, 3)) ms per step (\(solver.episodes) episodes, \(solver.steps) steps each, \(f(solver.meanBodies, 1)) bodies on average).\n"

        if let rest, let solver = restSolver {
            out += "\n## Rest test\n\n"
            out += "Each usual test episode's last row, if at least 75% of its bodies are asleep there (\(rest.episodes) of \(rest.episodes + rest.skipped)), "
            out += "woken where it lies, velocities zeroed, the grab let go, then stepped \(rest.steps) steps. Nothing should move.\n\n"
            let seconds = max(rest.asleep.count, solver.asleep.count)
            var rows: [(String, String, String)] = [
                ("mean speed (mm/s)", f(rest.meanSpeed, 2), f(solver.meanSpeed, 2)),
                ("speed on the first step (mm/s)", f(rest.firstSpeed, 2), f(solver.firstSpeed, 2)),
                ("speed over the last second (mm/s)", f(rest.lateSpeed, 2), f(solver.lateSpeed, 2)),
                ("awake body-steps faster than the sleep speed", f(100 * rest.fastShare, 1) + " %", f(100 * solver.fastShare, 1) + " %"),
                ("awake body-steps turning faster than the sleep turn", f(100 * rest.turningShare, 1) + " %", f(100 * solver.turningShare, 1) + " %")
            ]
            for s in 0..<seconds {
                func at(_ r: RestResult) -> String { s < r.asleep.count ? f(100 * r.asleep[s], 1) + " %" : "-" }
                rows.append(("asleep after \(s + 1) s", at(rest), at(solver)))
            }
            rows.append(("drift at the end, mean (mm)", f(rest.drift, 1), f(solver.drift, 1)))
            rows.append(("drift at the end, largest (mm)", f(rest.maxDrift, 0), f(solver.maxDrift, 0)))
            out += "|  | network | solver |\n|---|---:|---:|\n"
            for (label, a, b) in rows { out += "| \(label) | \(a) | \(b) |\n" }
        }

        out += "\n## Determinism\n\n"
        func network(_ name: String, _ c: NetworkCheck) -> String {
            c.identical ? "- \(name): \(c.calls) calls on one batch (\(c.outputs) outputs each): bit-identical.\n"
                : "- \(name): \(c.calls) calls on one batch (\(c.outputs) outputs each) differ, largest absolute difference \(c.maxDifference).\n"
        }
        func poses(_ name: String, _ c: PoseCheck) -> String {
            c.identical ? "- \(name): \(c.tracks) tracks, \(c.steps) steps, run twice with fresh worlds: every position and rotation bit-identical.\n"
                : "- \(name): \(c.tracks) tracks, \(c.steps) steps, run twice with fresh worlds, differ: largest position difference \(c.maxPositionDifference) m, largest rotation component difference \(c.maxRotationDifference).\n"
        }
        out += network("Network alone, default device", determinism.network)
        if let cpu = determinism.networkCPU { out += network("Network alone, CPU device", cpu) }
        out += poses("Physics alone (stepped by the true motion)", determinism.physics)
        out += poses("Whole rollout", determinism.whole)
        return out
    }
}
