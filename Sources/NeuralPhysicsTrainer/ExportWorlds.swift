import Foundation
import simd
import EngineCore
import Physics
import NeuralPhysics

/// `export-worlds [--fixtures] [--dataset NAME [--split test|train|val|all] [--limit N]] [--suite mixed|heldOut|big|blasts --seeds A..B]
/// [--trace STEPS [--substeps]] [--to DIR]`:
/// for each pile spec, the exact tables the engine's CPU solver steps (so the Warp port loads the same inputs bit for
/// bit) and the CPU's first STEPS steps stage by stage, into DIR (default ~/MetalRendererNeuralPhysics/worlds), one
/// `<name>.safetensors` each. Structs are written as raw words (u32; Python views them as float32 where they are).
///
/// Tensors (B bodies, S statics): `params` u32 [40] (GPUPhysicsParams); `bodies` u32 [B,32], `statics` u32 [S,32]
/// (GPUPhysicsBody); `staticBounds` f32 [S,8] (lo xyz, 0, hi xyz, 0); `shapes` u32 [K,16] (GPUPhysicsShape);
/// `samples` f32 [N,4]; `sdf.ids` i32 [R] (the engine's SDF shape id of each row, see below); `sdf.ranges` i32 [R,2]; `sdf.nodes.f` f32 [M,13] (params 4, position 3, inverse rotation
/// x y z w, scale, smooth); `sdf.nodes.i` i32 [M,5] (kind, op, first, count, plain); `sdf.planes` f32 [P,4];
/// `volumes.lo` f32 [V,4] (lo xyz, cell); `volumes.dims` i32 [V,4] (dims xyz, first sample in `volumes.cells`);
/// `volumes.border` f32 [V]; `volumes.cells` f32 [total] (the Float16 samples, volume after volume);
/// `constants` f32 [B,16] (each body's network constants, `BodyConstants.of`, in ConstantsFile's row layout).
/// With `--trace T`, per step t: `trace.before` u32 [T,B,32], `trace.grab` u32 [T,12] (as the step starts, after the
/// pile's commands), `trace.pairs` u32 [T,B*maxPairs,4], `trace.pairCounts` u32 [T,B], `trace.contacts`
/// u32 [T,B*maxPairs*maxContacts,16] (after `beginStep`), `trace.after` u32 [T,B,32], `trace.pairsAfter`
/// (the pairs after the step: `pad` holds the colours).
/// Always, the pile's commands for every step 0..<episodeSteps, as `PileScene.apply` takes them: `commands.grab` f32
/// [T,8] (kind: 0 nothing, 1 start, 2 move, 3 end; the body (world-local); the anchor xyz (body space); the move xyz
/// of kind 2: `displacement(step) - displacement(step - 1)`, else 0) and `commands.events` f32 [E,10], in the spec's
/// order (the order `apply` runs a step's events in): step, kind (0 shot, 1 blast), body (a shot's; -1 for a blast),
/// origin xyz, then a shot's direction xyz and speed, or a blast's radius, push, 0, 0.
/// Only the SDF shapes some shape names are written (the world pads its table to the largest id, a million rows for a
/// pile's statics): a shape's `info.w` is then its row in `sdf.ranges` (the engine's id is `sdf.ids[row]`).
/// Empty tables are written as [0,n] tensors.
/// `kinds` i32 [B]: each body's shape kind (box 0, sphere 1, cylinder 2, capsule 3, cone 4, torus 5, cell 6, volume 7; in a
/// held-out spec cell 8 and volume 9; a shot's ball 1). Metadata `suite` is the suite's name, or "".
/// `--suite S --seeds A..B` (A, B inclusive) writes `<S>-<seed>.safetensors` per seed, untraced unless `--trace`: `mixed`
/// (`.all` mix), `heldOut` (`.heldOut` mix), `big` (a classic pile tiled to 4096 bodies), `blasts` (a classic pile with no
/// grab and one blast at step 300, its origin, radius and push drawn from a generator of its own).
func exportWorlds(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["fixtures", "substeps"])
    let directory = options.values["to"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MetalRendererNeuralPhysics/worlds")
    let steps = options.values["trace"].flatMap { Int($0) } ?? 0
    let limit = options.values["limit"].flatMap { Int($0) }
    let split = options.values["split"] ?? "test"
    var specs: [(name: String, spec: PileSpec, suite: String)] = []
    let usage = "usage: export-worlds [--fixtures] [--dataset NAME [--split test|train|val|all] [--limit N]] [--suite mixed|heldOut|big|blasts --seeds A..B] [--trace STEPS] [--to DIR]"
    var suiteName = ""
    var seeds: ClosedRange<UInt64> = 0...0
    if let suite = options.values["suite"] {
        let parts = (options.values["seeds"] ?? "").components(separatedBy: "..")
        guard WorldExporter.suiteNames.contains(suite), parts.count == 2, let a = UInt64(parts[0]), let b = UInt64(parts[1]), a <= b else {
            print(usage)
            return 2
        }
        suiteName = suite
        seeds = a...b
    } else if options.values["seeds"] != nil {
        print(usage)
        return 2
    }
    do {
        if options.flags.contains("fixtures") {
            for pile in WorldExporter.fixturePiles {
                specs.append((pile.name, PileScene.spec(seed: pile.seed, far: pile.far, mix: pile.mix), ""))
            }
        }
        if let name = options.values["dataset"] {
            let dataset = try Dataset.open(root: options.root(name: name))
            var entries = dataset.index.episodes.filter { split == "all" || $0.split.rawValue == split }
            if let limit { entries = Array(entries.prefix(limit)) }
            for e in entries { specs.append(("\(name)-\(e.seed)", PileScene.spec(seed: e.seed, far: e.far, mix: .classic), "")) }
        }
        if !suiteName.isEmpty {
            for seed in seeds { specs.append(("\(suiteName)-\(seed)", WorldExporter.suiteSpec(suiteName, seed: seed), suiteName)) }
        }
        guard !specs.isEmpty else {
            print(usage)
            return 2
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var total = 0
        for (name, spec, suite) in specs {
            let url = directory.appendingPathComponent("\(name).safetensors")
            let (tensors, metadata) = try WorldExporter.tensors(spec, name: name, trace: steps, substeps: options.flags.contains("substeps"), suite: suite)
            try SafeTensors.write(tensors, metadata: metadata, to: url)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            total += size
            print(String(format: "  %@: %d bodies, %.1f MB", name, spec.bodies.count, Double(size) / 1_048_576))
        }
        print(String(format: "%d files, %.1f MB, in %@", specs.count, Double(total) / 1_048_576, directory.path))
        return 0
    } catch {
        print("export-worlds: \(error)")
        return 1
    }
}

private struct WorldFailure: Error, CustomStringConvertible { var description: String }

enum WorldExporter {
    struct Pile {
        var mix: PileMix
        var seed: UInt64
        var far: Bool
        var name: String { "\(mix.rawValue)-\(seed)\(far ? "-far" : "")" }
    }

    /// The piles `export-fixtures` writes.
    static let fixturePiles: [Pile] = {
        var out: [Pile] = []
        for s: UInt64 in [269, 300100, 300101] { out.append(Pile(mix: .classic, seed: s, far: false)) }
        out.append(Pile(mix: .classic, seed: 300102, far: true))
        for s: UInt64 in [300000, 300001, 300002] { out.append(Pile(mix: .all, seed: s, far: false)) }
        out.append(Pile(mix: .all, seed: 300003, far: true))
        for s: UInt64 in [300000, 300001] { out.append(Pile(mix: .heldOut, seed: s, far: false)) }
        return out
    }()

    static let suiteNames: Set<String> = ["mixed", "heldOut", "big", "blasts"]

    /// A suite's spec for `seed`.
    static func suiteSpec(_ suite: String, seed s: UInt64) -> PileSpec {
        switch suite {
        case "mixed": return PileScene.spec(seed: s, far: false, mix: .all)
        case "heldOut": return PileScene.spec(seed: s, far: false, mix: .heldOut)
        case "big": return PileScene.tiled(PileScene.spec(seed: s, far: false, mix: .classic), count: 4096)
        default:
            var spec = PileScene.spec(seed: s, far: false, mix: .classic)
            spec.grab = nil
            var rng = SplitMix64(seed: s ^ 0xB1A5_7000_0000_0000)
            let dx = rng.range(-0.5, 0.5), dz = rng.range(-0.5, 0.5)
            let r = rng.range(1, 2), p = rng.range(3, 8)
            var cx: Float = 0, cz: Float = 0
            for b in spec.bodies { cx += b.transform.columns.3.x; cz += b.transform.columns.3.z }
            let n = Float(max(spec.bodies.count, 1))
            cx /= n; cz /= n
            spec.events = [.blast(step: 300, origin: SIMD3(cx + dx, 0.3, cz + dz), radius: r, push: p)]
            return spec
        }
    }

    /// Each body's shape kind (the file header): the spec's bodies', then 1 (sphere) for the shots' balls.
    static func kinds(_ spec: PileSpec, bodies B: Int) -> [Int32] {
        let heldOut = spec.mix == .heldOut
        var out: [Int32] = spec.bodies.map { b in
            switch b.shape {
            case .box: return 0
            case .sphere: return 1
            case .cylinder: return 2
            case .capsule: return 3
            case .cone: return 4
            case .torus: return 5
            case .cell: return heldOut ? 8 : 6
            case .volume: return heldOut ? 9 : 7
            }
        }
        while out.count < B { out.append(1) }
        return Array(out.prefix(B))
    }

    /// An array of structs as the words of their bytes.
    static func words<T>(_ a: [T]) -> [UInt32] {
        precondition(MemoryLayout<T>.stride % 4 == 0)
        return a.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
    }

    static func tensors(_ spec: PileSpec, name: String, trace steps: Int, substeps: Bool = false, suite: String = "") throws -> ([SafeTensors.Tensor], [String: String]) {
        let world = PileScene.world(spec)
        _ = world.shapeData
        guard let table = world.shapeTable else { throw WorldFailure(description: "no shape table") }
        let B = world.bodies.count, S = world.statics.count
        let bodyConstants = BodyConstants.of(spec, world)
        var t: [SafeTensors.Tensor] = []
        t.append(.init("params", words([world.params]), shape: [40]))
        t.append(.init("bodies", words(world.bodies), shape: [B, 32]))
        t.append(.init("statics", words(world.statics), shape: [S, 32]))
        t.append(.init("staticBounds", world.staticBounds.flatMap { [$0.lo.x, $0.lo.y, $0.lo.z, 0, $0.hi.x, $0.hi.y, $0.hi.z, 0] },
                       shape: [world.staticBounds.count, 8]))
        // (The world numbers SDF shapes by id and pads the table up to the largest: a pile's statics are ids from
        // 1_000_000, so the engine's table has a million copies. Only the SDF shapes some shape names are written,
        // in id order; their shapes' `info.w` is the row in `sdf.ranges`, and `sdf.ids` the id it had.)
        var shapes = Array(table.shapes)
        var used: [Int] = []
        for s in shapes where s.info.x == 0 { used.append(Int(s.info.w)) }
        used = Array(Set(used)).sorted()
        var row: [Int: UInt32] = [:]
        for (r, id) in used.enumerated() { row[id] = UInt32(r) }
        for i in shapes.indices where shapes[i].info.x == 0 { shapes[i].info.w = row[Int(shapes[i].info.w)]! }
        t.append(.init("shapes", words(shapes), shape: [shapes.count, 16]))
        let samples = Array(table.samples)
        t.append(.init("samples", samples.flatMap { [$0.x, $0.y, $0.z, $0.w] }, shape: [samples.count, 4]))
        var ranges: [SIMD2<Int32>] = [], nodes: [PhysicsSDFNode] = []
        for id in used {
            let r = table.sdfRanges[id]
            ranges.append(SIMD2(Int32(nodes.count), r.y))
            nodes += table.nodes[Int(r.x)..<Int(r.x + r.y)]
        }
        t.append(.init("sdf.ids", used.map { Int32($0) }, shape: [used.count]))
        t.append(.init("sdf.ranges", ranges.flatMap { [$0.x, $0.y] }, shape: [ranges.count, 2]))
        t.append(.init("sdf.nodes.f", nodes.flatMap { n -> [Float] in
            let q = n.inverse.vector
            return [n.params.x, n.params.y, n.params.z, n.params.w, n.position.x, n.position.y, n.position.z,
                    q.x, q.y, q.z, q.w, n.scale, n.smooth]
        }, shape: [nodes.count, 13]))
        t.append(.init("sdf.nodes.i", nodes.flatMap { n -> [Int32] in
            [Int32(n.kind.rawValue), Int32(n.op), Int32(n.first), Int32(n.count), n.plain ? 1 : 0]
        }, shape: [nodes.count, 5]))
        t.append(.init("sdf.planes", table.planes.flatMap { [$0.x, $0.y, $0.z, $0.w] }, shape: [table.planes.count, 4]))
        let volumes = Array(table.volumes)
        var cells: [Float] = [], dims: [Int32] = []
        for v in volumes {
            dims += [Int32(v.dims.x), Int32(v.dims.y), Int32(v.dims.z), Int32(cells.count)]
            cells += v.samples.map { Float($0) }
        }
        t.append(.init("volumes.lo", volumes.flatMap { [$0.lo.x, $0.lo.y, $0.lo.z, $0.cell] }, shape: [volumes.count, 4]))
        t.append(.init("volumes.dims", dims, shape: [volumes.count, 4]))
        t.append(.init("volumes.border", volumes.map(\.border), shape: [volumes.count]))
        t.append(.init("volumes.cells", cells, shape: [cells.count]))

        t.append(.init("constants", bodyConstants.flatMap { c -> [Float] in
            [c.kind.x, c.kind.y, c.kind.z, c.extents.x, c.extents.y, c.extents.z, c.logMass, c.logMoments.x, c.logMoments.y, c.logMoments.z,
             c.friction, c.restitution, c.radius, 0, 0, 0]
        }, shape: [bodyConstants.count, BodyConstants.width]))
        t.append(.init("kinds", kinds(spec, bodies: B), shape: [B]))

        t += commands(spec)
        if steps > 0 { t += try trace(spec, steps: steps, bodies: B, substeps: substeps) }

        func num(_ f: Float) -> Double { Double("\(f)") ?? Double(f) }
        let constants: [String: Any] = [
            "maxPairs": PhysicsWorld.maxPairs, "maxContacts": PhysicsWorld.maxContacts, "maxColours": PhysicsWorld.maxColours,
            "maxRounds": PhysicsWorld.maxRounds, "contactRefresh": PhysicsWorld.contactRefresh,
            "staticBit": PhysicsWorld.staticBit, "none": PhysicsWorld.none, "leftover": PhysicsWorld.leftover,
            "oneSided": PhysicsWorld.oneSided, "idlePair": PhysicsWorld.idlePair,
            "asleep": PhysicsWorld.asleep, "kinematicBit": PhysicsWorld.kinematicBit, "disabledBit": PhysicsWorld.disabledBit,
            "pieceBit": PhysicsWorld.pieceBit, "anchoredBit": PhysicsWorld.anchoredBit,
            "stepLength": num(PhysicsWorld.stepLength), "topSpeed": num(PhysicsWorld.topSpeed), "pushSpeed": num(PhysicsWorld.pushSpeed),
            "holdPull": num(PhysicsWorld.holdPull), "holdDamping": num(PhysicsWorld.holdDamping),
            "margin": num(PhysicsWorld.margin), "cellSpeed": num(PhysicsWorld.cellSpeed),
            "sleepTurn": num(PhysicsWorld.sleepTurn), "wakeTurn": num(PhysicsWorld.wakeTurn),
            "rollingResistance": num(PhysicsWorld.rollingResistance), "spinningResistance": num(PhysicsWorld.spinningResistance),
            "gyration": num(PhysicsWorld.gyration),
            "gravity": [num(world.gravity.x), num(world.gravity.y), num(world.gravity.z)],
            "episodeSteps": PileScene.episodeSteps
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: constants, options: [.sortedKeys]), as: UTF8.self)
        let metadata = ["format": "1", "name": name, "seed": String(spec.seed), "mix": spec.mix.rawValue, "far": spec.far ? "1" : "0",
                        "substeps": String(world.substeps), "bodies": String(B), "statics": String(S), "trace": String(steps),
                        "constants": json, "suite": suite]
        return (t, metadata)
    }

    /// The spec's commands (the file header): the branches of `PileScene.apply`'s grab code, and the events.
    static func commands(_ spec: PileSpec) -> [SafeTensors.Tensor] {
        let T = PileScene.episodeSteps
        var grab = [Float](repeating: 0, count: T * 8)
        if let g = spec.grab {
            for step in 0..<T {
                var row = [Float](repeating: 0, count: 8)
                if step == g.start {
                    row[0] = 1
                    row[1] = Float(g.body)
                    row[2] = g.anchor.x; row[3] = g.anchor.y; row[4] = g.anchor.z
                } else if step > g.start && step < g.end {
                    let move = g.displacement(step: step) - g.displacement(step: step - 1)
                    row[0] = 2
                    row[5] = move.x; row[6] = move.y; row[7] = move.z
                } else if step == g.end {
                    row[0] = 3
                }
                for k in 0..<8 { grab[step * 8 + k] = row[k] }
            }
        }
        var events: [Float] = []
        for e in spec.events {
            switch e {
            case .shot(let step, let body, let o, let d, let speed):
                events += [Float(step), 0, Float(body), o.x, o.y, o.z, d.x, d.y, d.z, speed]
            case .blast(let step, let o, let radius, let push):
                events += [Float(step), 1, -1, o.x, o.y, o.z, radius, push, 0, 0]
            }
        }
        return [.init("commands.grab", grab, shape: [T, 8]), .init("commands.events", events, shape: [spec.events.count, 10])]
    }

    /// The first `steps` steps, stage by stage (PhysicsWorld.step is `beginStep`, `solveSubsteps`, `endStep`).
    /// With `substeps` (`--substeps`), every body after each substep (`trace.substeps` u32 [T,substeps,B,32]) and the
    /// contacts after each mid-step refresh (`trace.refreshed` u32 [T,groups-1,C,16], `trace.refreshedPairs`): the
    /// substeps' loop is run here stage by stage, as `solveSubsteps` runs it for a pile (no liquids, particles, cloth,
    /// soft bodies, flesh or cars), checked bit for bit against a twin world stepped by `step()`.
    static func trace(_ spec: PileSpec, steps T: Int, bodies B: Int, substeps: Bool = false) throws -> [SafeTensors.Tensor] {
        let world = PileScene.world(spec)
        let twin = substeps ? PileScene.world(spec) : nil
        var before: [UInt32] = [], grab: [UInt32] = [], pairs: [UInt32] = [], counts: [UInt32] = []
        var contacts: [UInt32] = [], after: [UInt32] = [], pairsAfter: [UInt32] = []
        var subs: [UInt32] = [], refreshed: [UInt32] = [], refreshedPairs: [UInt32] = []
        for step in 0..<T {
            PileScene.apply(spec, step: step, to: world)
            before += words(world.bodies)
            grab += words([world.grab])
            PhysicsPool.shared.run {
                let (p, start) = world.beginStep()
                pairs += words(world.pairs)
                counts += world.pairCounts
                contacts += words(world.contacts)
                if substeps {
                    world.colourPairs()
                    for sub in 0..<world.substeps {
                        if sub > 0 && sub % PhysicsWorld.contactRefresh == 0 {
                            world.listMoving()
                            world.narrowPhase(p, refresh: true)
                            refreshed += words(world.contacts)
                            refreshedPairs += words(world.pairs)
                        }
                        world.integrate(p, sub: sub)
                        world.solvePositions(p)
                        world.solveVelocities(p)
                        subs += words(world.bodies)
                    }
                } else {
                    world.solveSubsteps(p)
                }
                world.endStep(p, start)
            }
            after += words(world.bodies)
            pairsAfter += words(world.pairs)
            if let twin {
                PileScene.apply(spec, step: step, to: twin)
                twin.step()
                guard words(twin.bodies) == words(world.bodies) else {
                    throw WorldFailure(description: "step \(step): the staged substeps aren't step()'s")
                }
            }
        }
        let P = world.pairs.count, C = world.contacts.count
        guard P == B * PhysicsWorld.maxPairs, C == P * PhysicsWorld.maxContacts, world.pairCounts.count == B else {
            throw WorldFailure(description: "pairs \(P), contacts \(C), counts \(world.pairCounts.count) for \(B) bodies")
        }
        var out: [SafeTensors.Tensor] = [
            .init("trace.before", before, shape: [T, B, 32]), .init("trace.grab", grab, shape: [T, 12]),
            .init("trace.pairs", pairs, shape: [T, P, 4]), .init("trace.pairCounts", counts, shape: [T, B]),
            .init("trace.contacts", contacts, shape: [T, C, 16]), .init("trace.after", after, shape: [T, B, 32]),
            .init("trace.pairsAfter", pairsAfter, shape: [T, P, 4])
        ]
        if substeps {
            let S = world.substeps, G = S / PhysicsWorld.contactRefresh - 1
            out += [.init("trace.substeps", subs, shape: [T, S, B, 32]), .init("trace.refreshed", refreshed, shape: [T, G, C, 16]),
                    .init("trace.refreshedPairs", refreshedPairs, shape: [T, G, P, 4])]
        }
        return out
    }
}
