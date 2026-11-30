import Foundation
import EngineCore
import MLX
import NeuralPhysics
import Physics

/// `spec <seed> [--far]`: what a seed builds: its kind, bodies, statics, grab and events.
func printSpec(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["far"])
    guard let seed = options.positional.first.flatMap({ UInt64($0) }) else {
        print("usage: spec <seed> [--far] [--mix classic|all|heldOut]")
        return 2
    }
    guard let mix = PileMix(rawValue: options.values["mix"] ?? "classic") else {
        print("--mix: one of \(PileMix.allCases.map(\.rawValue).joined(separator: ", "))")
        return 2
    }
    let s = PileScene.spec(seed: seed, far: options.flags.contains("far"), mix: mix)
    let kinds = s.bodies.reduce(into: [String: Int]()) { n, b in n[b.shape.kindName, default: 0] += 1 }
    let counts = kinds.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    print("seed \(seed)\(s.far ? " far" : ""): \(s.kind.rawValue), \(s.bodies.count) bodies (\(counts))")
    for st in s.statics {
        switch st {
        case .plane: print("  plane")
        case .box(let h, let t): print("  box \(h) at \(PhysicsMath.xyz(t.columns.3))")
        case .ramp(let h, let t): print("  ramp \(h) at \(PhysicsMath.xyz(t.columns.3))")
        case .bowl(let r, let t): print("  bowl r \(r) at \(PhysicsMath.xyz(t.columns.3))")
        case .heightfield(let lo, let cell, let side, _): print("  heightfield from \(lo), \(side) samples \(cell) apart")
        case .compound(_, let t): print("  compound at \(PhysicsMath.xyz(t.columns.3))")
        }
    }
    let top = s.bodies.map { $0.transform.columns.3.y }.max() ?? 0
    print("  highest body starts at y \(top)")
    if let g = s.grab { print("  grab: body \(g.body), steps \(g.start)-\(g.end)") }
    for e in s.events { print("  event at step \(e.step): \(e)") }
    return 0
}

/// `bench-stepper [--seed S] [--far] [--steps N] [--weights PATH] [--cpu] [--module] [--precision P]`: the app's stepper (NeuralStepper)
/// alone, outside the app, on a pile (without its grab and events) for N steps: its ms per step by part, and the
/// solver's. `--module` steps with training's forward instead of `GNNInference`'s (the cost before it).
func benchStepper(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["far", "cpu", "module"])
    let seed = options.values["seed"].flatMap { UInt64($0) } ?? 39
    let steps = options.values["steps"].flatMap { Int($0) } ?? 600
    let url = options.values["weights"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
    do {
        Memory.cacheLimit = 1 << 30
        let loaded = try Surrogate(url: url)
        var surrogate = options.flags.contains("module") ? loaded.steppingTheModule() : loaded
        if let p = try precision(options) { surrogate = surrogate.stepping(in: p) }
        var spec = PileScene.spec(seed: seed, far: options.flags.contains("far"))
        spec.grab = nil
        spec.events = []
        func run(_ name: String) {
            let world = PileScene.world(spec)
            let stepper = NeuralStepper(surrogate: surrogate, world: world, constants: BodyConstants.of(spec, world))
            world.use(stepper)
            let t0 = Date()
            PhysicsPool.shared.run { for _ in 0..<steps { world.step() } }
            let total = Date().timeIntervalSince(t0) * 1000 / Double(steps), t = stepper.timing, n = Double(t.steps) / 1000
            print(String(format: "%@: %d bodies, %d steps, ms per step %.2f: features %.2f, network %.2f, integrate %.2f, the rest (broad, narrow, settle) %.2f",
                         name, world.bodies.count, steps, total, t.features / n, t.network / n, t.integrate / n,
                         total - (t.features + t.network + t.integrate) / n))
        }
        if options.flags.contains("cpu") {
            Device.withDefaultDevice(.cpu) { run("network on the CPU") }
        } else {
            run("network on the GPU")
        }
        let world = PileScene.world(spec), t0 = Date()
        PhysicsPool.shared.run { for _ in 0..<steps { world.step() } }
        print(String(format: "solver: %.2f ms per step", Date().timeIntervalSince(t0) * 1000 / Double(steps)))
        return 0
    } catch {
        print("bench-stepper: \(error)")
        return 1
    }
}

/// `bench-curve [--counts 256,512,...] [--steps N] [--from S] [--weights PATH] [--cpu] [--module] [--precision P]`: the stepper's and the solver's
/// ms per step on piles of growing body count (tiles of seed 39's pile), after S untimed steps; the table is printed
/// and written to `~/MetalRendererNeuralPhysics/bench-curve.md`.
func benchCurve(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["cpu", "module"])
    let counts = options.values["counts"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? [256, 512, 1024, 2048, 4096, 8192, 16384]
    let steps = options.values["steps"].flatMap { Int($0) } ?? 120
    let from = options.values["from"].flatMap { Int($0) } ?? 10
    let url = options.values["weights"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
    guard !counts.isEmpty, steps > 0 else {
        print("usage: bench-curve [--counts 256,512,...] [--steps N] [--from S] [--weights PATH] [--cpu] [--module] [--precision P]")
        return 2
    }
    do {
        Memory.cacheLimit = 1 << 30
        let loaded = try Surrogate(url: url)
        var surrogate = options.flags.contains("module") ? loaded.steppingTheModule() : loaded
        if let p = try precision(options) { surrogate = surrogate.stepping(in: p) }
        let base = PileScene.spec(seed: 39, far: false)
        let device = options.flags.contains("cpu") ? "CPU" : "GPU"
        var lines = ["| bodies | stepper ms | features | network | integrate | rest | solver ms | stepper / solver |",
                     "|---:|---:|---:|---:|---:|---:|---:|---:|"]
        print(lines[0])
        print(lines[1])
        for count in counts {
            let spec = PileScene.tiled(base, count: count)
            var stepper = (total: 0.0, features: 0.0, network: 0.0, integrate: 0.0)
            func runStepper() {
                let world = PileScene.world(spec)
                let neural = NeuralStepper(surrogate: surrogate, world: world, constants: BodyConstants.of(spec, world))
                world.use(neural)
                PhysicsPool.shared.run {
                    for _ in 0..<from { world.step() }
                    let before = neural.timing
                    let t0 = Date()
                    for _ in 0..<steps { world.step() }
                    let took = Date().timeIntervalSince(t0) * 1000 / Double(steps), after = neural.timing, n = Double(steps)
                    stepper = (took, 1000 * (after.features - before.features) / n, 1000 * (after.network - before.network) / n,
                               1000 * (after.integrate - before.integrate) / n)
                }
            }
            if options.flags.contains("cpu") { Device.withDefaultDevice(.cpu) { runStepper() } } else { runStepper() }
            var solver = 0.0
            do {
                let world = PileScene.world(spec)
                PhysicsPool.shared.run {
                    for _ in 0..<from { world.step() }
                    let t0 = Date()
                    for _ in 0..<steps { world.step() }
                    solver = Date().timeIntervalSince(t0) * 1000 / Double(steps)
                }
            }
            let rest = stepper.total - stepper.features - stepper.network - stepper.integrate
            let row = String(format: "| %d | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f |", spec.bodies.count, stepper.total, stepper.features,
                             stepper.network, stepper.integrate, rest, solver, stepper.total / max(solver, 1e-9))
            print(row)
            lines.append(row)
        }
        let forward = options.flags.contains("module") ? " (the module's forward)" : ""
        let text = "# Cost curve of the stepper\n\nms per step on piles of seed 39 tiled on a grid (plane only), network on the \(device)\(forward), "
            + "\(steps) timed steps after \(from) untimed ones. rest = broad, narrow, settle.\n\n" + lines.joined(separator: "\n") + "\n"
        let out = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MetalRendererNeuralPhysics/bench-curve.md")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: out, atomically: true, encoding: .utf8)
        print("written \(out.path)")
        return 0
    } catch {
        print("bench-curve: \(error)")
        return 1
    }
}
