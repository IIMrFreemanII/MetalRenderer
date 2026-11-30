import Foundation
import simd
import MLX
import EngineCore
import Physics
import NeuralPhysics

/// `export-fixtures [--to DIR]`: what the Python work (the PyTorch network and contacts, the Warp reference solver)
/// needs from the engine, written to DIR (default ~/MetalRendererNeuralPhysics/fixtures): the piles' specs as JSON,
/// the mesh volumes, each pile's finished shapes and recorded contacts, and the app's network's graphs and outputs.
func exportFixtures(_ arguments: [String]) -> Int32 {
    var directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MetalRendererNeuralPhysics/fixtures")
    var i = 0
    while i < arguments.count {
        switch arguments[i] {
        case "--to":
            guard i + 1 < arguments.count else { print("--to needs a directory"); return 2 }
            directory = URL(fileURLWithPath: (arguments[i + 1] as NSString).expandingTildeInPath)
            i += 1
        default:
            print("usage: export-fixtures [--to DIR]")
            return 2
        }
        i += 1
    }
    do {
        try FixtureExporter(directory: directory).run()
        return 0
    } catch {
        print("export-fixtures: \(error)")
        return 1
    }
}

private struct FixtureFailure: Error, CustomStringConvertible { var description: String }

private struct FixtureExporter {
    let directory: URL

    struct Pile {
        var mix: PileMix
        var seed: UInt64
        var far: Bool
        var name: String { "\(mix.rawValue)-\(seed)\(far ? "-far" : "")" }
    }

    static let piles: [Pile] = {
        var out: [Pile] = []
        for s: UInt64 in [269, 300100, 300101] { out.append(Pile(mix: .classic, seed: s, far: false)) }
        out.append(Pile(mix: .classic, seed: 300102, far: true))
        for s: UInt64 in [300000, 300001, 300002] { out.append(Pile(mix: .all, seed: s, far: false)) }
        out.append(Pile(mix: .all, seed: 300003, far: true))
        for s: UInt64 in [300000, 300001] { out.append(Pile(mix: .heldOut, seed: s, far: false)) }
        return out
    }()

    // MARK: Running

    func run() throws {
        let fm = FileManager.default
        for sub in ["specs", "shapes", "contacts"] {
            try fm.createDirectory(at: directory.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        var files: [URL] = []
        for pile in FixtureExporter.piles {
            let spec = PileScene.spec(seed: pile.seed, far: pile.far, mix: pile.mix)
            files.append(try writeSpec(spec, pile))
            files.append(try writeShapes(spec, pile))
            files.append(try writeContacts(spec, pile))
            print("  \(pile.name): \(spec.bodies.count) bodies, \(spec.kind.rawValue)")
        }
        files.append(try writeVolumes())
        files.append(try writeGraphs())
        print("")
        for f in files {
            let size = (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            let relative = String(f.path.dropFirst(directory.path.count + 1))
            print(String(format: "%@  %.1f KB", relative, Double(size) / 1024))
        }
    }

    // MARK: JSON helpers

    /// A Float as the number it prints as (0.1, not 0.10000000149011612).
    static func num(_ f: Float) -> Double { Double("\(f)") ?? Double(f) }
    static func vec(_ v: SIMD2<Float>) -> [Double] { [num(v.x), num(v.y)] }
    static func vec(_ v: SIMD3<Float>) -> [Double] { [num(v.x), num(v.y), num(v.z)] }
    static func vec(_ v: SIMD4<Float>) -> [Double] { [num(v.x), num(v.y), num(v.z), num(v.w)] }
    /// Column-major.
    static func matrix(_ m: float4x4) -> [Double] {
        [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { vec($0) }
    }

    static func shape(_ s: PileShape) -> [String: Any] {
        switch s {
        case .box(let h): return ["kind": "box", "halfExtents": vec(h)]
        case .sphere(let r): return ["kind": "sphere", "radius": num(r)]
        case .cylinder(let h, let r): return ["kind": "cylinder", "halfHeight": num(h), "radius": num(r)]
        case .capsule(let h, let r): return ["kind": "capsule", "halfLength": num(h), "radius": num(r)]
        case .cone(let h, let b, let t): return ["kind": "cone", "halfHeight": num(h), "bottom": num(b), "top": num(t)]
        case .torus(let major, let minor): return ["kind": "torus", "major": num(major), "minor": num(minor)]
        case .cell(let planes, let lo, let hi): return ["kind": "cell", "planes": planes.map { vec($0) }, "lo": vec(lo), "hi": vec(hi)]
        case .volume(let index, let scale): return ["kind": "volume", "index": index, "scale": num(scale)]
        }
    }

    static func primitive(_ p: SDFShape.Primitive) -> [String: Any] {
        switch p {
        case .sphere(let r): return ["kind": "sphere", "radius": num(r)]
        case .box(let h, let rounding): return ["kind": "box", "halfExtents": vec(h), "rounding": num(rounding)]
        case .torus(let major, let minor): return ["kind": "torus", "major": num(major), "minor": num(minor)]
        case .capsule(let h, let r): return ["kind": "capsule", "halfLength": num(h), "radius": num(r)]
        case .cylinder(let h, let r, let rounding): return ["kind": "cylinder", "halfHeight": num(h), "radius": num(r), "rounding": num(rounding)]
        case .cone(let h, let b, let t): return ["kind": "cone", "halfHeight": num(h), "bottom": num(b), "top": num(t)]
        case .volume(let index): return ["kind": "volume", "index": index]
        case .cell(let planes, let lo, let hi): return ["kind": "cell", "planes": planes.map { vec($0) }, "lo": vec(lo), "hi": vec(hi)]
        }
    }

    static func nodes(_ s: SDFShape) -> [[String: Any]] {
        s.nodes.map { n in
            let op: String
            switch n.op {
            case .union: op = "union"
            case .subtract: op = "subtract"
            case .intersect: op = "intersect"
            }
            return ["primitive": primitive(n.primitive), "op": op, "smooth": num(n.smooth), "position": vec(n.position),
                    "rotation": vec(n.rotation.vector), "scale": num(n.scale)]
        }
    }

    /// What `PileScene.world` gives each static (its friction and restitution: addPlane's defaults, the heightfield's,
    /// 0.6 and 0.2 for the SDF ones).
    static func staticJSON(_ s: PileStatic) -> [String: Any] {
        switch s {
        case .plane:
            return ["kind": "plane", "friction": num(0.6), "restitution": num(0.2)]
        case .box(let h, let t):
            return ["kind": "box", "halfExtents": vec(h), "transform": matrix(t), "friction": num(0.6), "restitution": num(0.2)]
        case .ramp(let h, let t):
            return ["kind": "ramp", "halfExtents": vec(h), "transform": matrix(t), "friction": num(0.6), "restitution": num(0.2)]
        case .bowl(let r, let t):
            let bowl = SDFShape([
                SDFShape.Node(.box(halfExtents: [1.1 * r, 0.35, 1.1 * r])),
                SDFShape.Node(.sphere(radius: r), .subtract, at: [0, 0.35 + 0.5 * r, 0])
            ])
            return ["kind": "bowl", "radius": num(r), "transform": matrix(t), "friction": num(0.6), "restitution": num(0.2), "sdf": nodes(bowl)]
        case .heightfield(let lo, let cell, let side, let heights):
            return ["kind": "heightfield", "lo": vec(lo), "cell": num(cell), "side": [side.x, side.y], "heights": heights.map(num),
                    "friction": num(0.7), "restitution": num(0.1)]
        case .compound(let shape, let t):
            return ["kind": "compound", "transform": matrix(t), "friction": num(0.6), "restitution": num(0.2), "sdf": nodes(shape)]
        }
    }

    static func write(json: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: url)
    }

    // MARK: Specs

    func specURL(_ pile: Pile) -> URL { directory.appendingPathComponent("specs/\(pile.name).json") }

    func writeSpec(_ spec: PileSpec, _ pile: Pile) throws -> URL {
        let bodies: [[String: Any]] = spec.bodies.map { b in
            ["shape": FixtureExporter.shape(b.shape), "transform": FixtureExporter.matrix(b.transform), "density": FixtureExporter.num(b.density),
             "friction": FixtureExporter.num(b.friction), "restitution": FixtureExporter.num(b.restitution),
             "velocity": FixtureExporter.vec(b.velocity), "spin": FixtureExporter.vec(b.spin)]
        }
        var grab: Any = NSNull()
        if let g = spec.grab {
            grab = ["body": g.body, "anchor": FixtureExporter.vec(g.anchor), "start": g.start, "end": g.end,
                    "points": g.points.map { FixtureExporter.vec($0) }] as [String: Any]
        }
        let events: [[String: Any]] = spec.events.map { e in
            switch e {
            case .shot(let step, let body, let origin, let direction, let speed):
                return ["kind": "shot", "step": step, "body": body, "origin": FixtureExporter.vec(origin),
                        "direction": FixtureExporter.vec(direction), "speed": FixtureExporter.num(speed)]
            case .blast(let step, let origin, let radius, let push):
                return ["kind": "blast", "step": step, "origin": FixtureExporter.vec(origin), "radius": FixtureExporter.num(radius),
                        "push": FixtureExporter.num(push)]
            }
        }
        let ball = PileScene.shotBall
        let world = PhysicsWorld(substeps: 16)
        let json: [String: Any] = [
            "format": 1, "seed": spec.seed, "mix": spec.mix.rawValue, "far": spec.far, "kind": spec.kind.rawValue,
            "steps": PileScene.episodeSteps, "dt": FixtureExporter.num(PhysicsWorld.stepLength), "substeps": world.substeps,
            "gravity": FixtureExporter.vec(world.gravity),
            "shotBall": ["radius": FixtureExporter.num(ball.radius), "density": FixtureExporter.num(ball.density),
                         "friction": FixtureExporter.num(ball.friction), "restitution": FixtureExporter.num(ball.restitution)],
            "bodies": bodies, "statics": spec.statics.map(FixtureExporter.staticJSON), "grab": grab, "events": events
        ]
        let url = specURL(pile)
        try FixtureExporter.write(json: json, to: url)
        return url
    }

    // MARK: Volumes

    func writeVolumes() throws -> URL {
        let v = PileScene.volumes
        var tensors: [SafeTensors.Tensor] = []
        var metadata: [String: String] = ["count": String(v.grids.count)]
        for (i, grid) in v.grids.enumerated() {
            tensors.append(SafeTensors.Tensor("volume.\(i).samples", grid.samples.map { Float($0) }, shape: [grid.dims.z, grid.dims.y, grid.dims.x]))
            let mesh = v.meshes[i]
            tensors.append(SafeTensors.Tensor("volume.\(i).positions", mesh.positions.flatMap { [$0.x, $0.y, $0.z] }, shape: [mesh.positions.count, 3]))
            tensors.append(SafeTensors.Tensor("volume.\(i).indices", mesh.indices, shape: [mesh.indices.count / 3, 3]))
            let info: [String: Any] = ["lo": FixtureExporter.vec(grid.lo), "cell": FixtureExporter.num(grid.cell),
                                       "dims": [grid.dims.x, grid.dims.y, grid.dims.z], "border": FixtureExporter.num(grid.border),
                                       "heldOut": i >= v.training]
            let data = try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
            metadata["volume.\(i)"] = String(decoding: data, as: UTF8.self)
        }
        let url = directory.appendingPathComponent("volumes.safetensors")
        try SafeTensors.write(tensors, metadata: metadata, to: url)
        return url
    }

    // MARK: Shapes

    func writeShapes(_ spec: PileSpec, _ pile: Pile) throws -> URL {
        let world = PileScene.world(spec)
        let shapes = world.shapes
        func f4(_ a: [SIMD4<Float>]) -> [Float] { a.flatMap { [$0.x, $0.y, $0.z, $0.w] } }
        func u4(_ a: [SIMD4<UInt32>]) -> [UInt32] { a.flatMap { [$0.x, $0.y, $0.z, $0.w] } }
        let samples = world.shapeSamples
        let tensors = [
            SafeTensors.Tensor("shapes.comPosition", f4(shapes.map(\.comPosition)), shape: [shapes.count, 4]),
            SafeTensors.Tensor("shapes.comRotation", f4(shapes.map(\.comRotation)), shape: [shapes.count, 4]),
            SafeTensors.Tensor("shapes.info", u4(shapes.map(\.info)), shape: [shapes.count, 4]),
            SafeTensors.Tensor("samples", f4(samples), shape: [samples.count, 4]),
            SafeTensors.Tensor("bodies.shape", world.bodies.map { $0.info.x }, shape: [world.bodies.count]),
            SafeTensors.Tensor("bodies.inverseMass", world.bodies.map { $0.position.w }, shape: [world.bodies.count]),
            SafeTensors.Tensor("bodies.inverseInertia", f4(world.bodies.map(\.invInertia)), shape: [world.bodies.count, 4]),
            SafeTensors.Tensor("statics.shape", world.statics.map { $0.info.x }, shape: [world.statics.count])
        ]
        let url = directory.appendingPathComponent("shapes/\(pile.name).safetensors")
        try SafeTensors.write(tensors, metadata: ["spec": specURL(pile).lastPathComponent], to: url)
        return url
    }

    // MARK: Contacts

    func writeContacts(_ spec: PileSpec, _ pile: Pile) throws -> URL {
        let episode = PileScene.record(spec)
        let contacts = StepContacts.find(spec, episode)
        let T = episode.steps, B = episode.bodyCount, P = contacts.pairBodies.count / 2
        let tensors = [
            SafeTensors.Tensor("state", episode.state, shape: [T + 1, B, Episode.stateWidth]),
            SafeTensors.Tensor("flags", episode.flags, shape: [T + 1, B]),
            SafeTensors.Tensor("grab", episode.grab, shape: [T + 1, Episode.grabWidth]),
            SafeTensors.Tensor("kicks", episode.kicks, shape: [episode.kicks.count / Episode.kickWidth, Episode.kickWidth]),
            SafeTensors.Tensor("contacts.pairStarts", contacts.pairStarts, shape: [contacts.pairStarts.count]),
            SafeTensors.Tensor("contacts.pairBodies", contacts.pairBodies, shape: [P, 2]),
            SafeTensors.Tensor("contacts.pairData", contacts.pairData, shape: [P, StepContacts.pairWidth]),
            SafeTensors.Tensor("contacts.flags", contacts.flags, shape: [T, B])
        ]
        let layout = "per pair: separation (m, negative when overlapping), normal xyz (world, out of B into A), A's contact point xyz "
            + "(world), B's contact point xyz (world), the pair's contact count"
        let url = directory.appendingPathComponent("contacts/\(pile.name).safetensors")
        try SafeTensors.write(tensors, metadata: ["pairWidth": String(StepContacts.pairWidth), "layout": layout], to: url)
        return url
    }

    // MARK: Graphs

    /// Classic seed 269's steps as the app's CPU network path builds them (a solver-stepped world, `Rollout.Track`'s
    /// window, `GraphWriter` with the weights' normaliser), and `GNNInference`'s float32 output for each.
    func writeGraphs() throws -> URL {
        let rows = [0, 30, 60, 120, 240, 480]
        // (The app's weights: the engine's `NeuralModels.pileURL` is internal to MetalRenderer, so its path is built here.)
        let weights = Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
        let surrogate = try Surrogate(url: weights)
        guard let module = surrogate.module as? ContactGNN else { throw FixtureFailure(description: "the app's network isn't a ContactGNN") }
        let network = GNNInference(module)
        let scale = GraphWriter.Scale(surrogate.normaliser)

        var spec = PileScene.spec(seed: 269, far: false)
        spec.grab = nil   // (as NeuralGPUNetworkTests' check: the scene's piles are stepped without it)
        let world = PileScene.world(spec)
        let constants = BodyConstants.of(spec, world)
        var track: Rollout.Track?
        var tensors: [SafeTensors.Tensor] = []
        for t in 0...(rows.max() ?? 0) {
            let before = spec.events.contains { $0.step == t } ? world.bodies : nil
            PileScene.apply(spec, step: t, to: world)
            if var tr = track { tr.advance(kicks: before); track = tr } else { track = Rollout.Track(world: world, constants: constants) }
            let (p, start) = PhysicsPool.shared.run { world.beginStep() }
            track!.capture()
            if rows.contains(t) {
                let batch = GraphWriter.batch([track!.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil, scale: scale)
                let N = batch.nodeCount, E = batch.edgeCount
                let out = network(surrogate.normaliser.tensors(batch))
                eval(out)
                let output = out.asArray(Float.self)
                tensors.append(SafeTensors.Tensor("graph.\(t).nodes", batch.nodes, shape: [N, FeatureLayout.node]))
                // (the writer's edges have one more row, all 0, for a missing neighbour: left out)
                tensors.append(SafeTensors.Tensor("graph.\(t).edges", Array(batch.edges.prefix(E * FeatureLayout.edge)), shape: [E, FeatureLayout.edge]))
                tensors.append(SafeTensors.Tensor("graph.\(t).senders", batch.senders, shape: [E]))
                tensors.append(SafeTensors.Tensor("graph.\(t).receivers", batch.receivers, shape: [E]))
                tensors.append(SafeTensors.Tensor("graph.\(t).output", output, shape: [N, FeatureLayout.target]))
            }
            PhysicsPool.shared.run {
                world.solveSubsteps(p)
                world.endStep(p, start)
            }
        }
        let normaliser = String(decoding: surrogate.normaliserJSON, as: UTF8.self)
        let rowsJSON = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        let url = directory.appendingPathComponent("graphs.safetensors")
        try SafeTensors.write(tensors, metadata: ["rows": rowsJSON, "weights": weights.lastPathComponent, "normaliser": normaliser], to: url)
        return url
    }
}
