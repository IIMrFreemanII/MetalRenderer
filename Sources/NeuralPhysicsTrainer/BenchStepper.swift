import Foundation
import EngineCore
import MLX
import NeuralPhysics
import Physics

/// `spec <seed> [--far]`: what a seed builds: its kind, bodies, statics, grab and events.
func printSpec(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["far"])
    guard let seed = options.positional.first.flatMap({ UInt64($0) }) else {
        print("usage: spec <seed> [--far]")
        return 2
    }
    let s = PileScene.spec(seed: seed, far: options.flags.contains("far"))
    let kinds = s.bodies.reduce(into: [0, 0, 0]) { n, b in
        switch b.shape {
        case .box: n[0] += 1
        case .sphere: n[1] += 1
        case .cylinder: n[2] += 1
        }
    }
    print("seed \(seed)\(s.far ? " far" : ""): \(s.kind.rawValue), \(s.bodies.count) bodies (\(kinds[0]) boxes, \(kinds[1]) spheres, \(kinds[2]) cylinders)")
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

/// `bench-stepper [--seed S] [--far] [--steps N] [--weights PATH] [--cpu]`: the app's stepper (NeuralStepper) alone,
/// outside the app, on a pile (without its grab and events) for N steps: its ms per step by part, and the solver's.
func benchStepper(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["far", "cpu"])
    let seed = options.values["seed"].flatMap { UInt64($0) } ?? 39
    let steps = options.values["steps"].flatMap { Int($0) } ?? 600
    let url = options.values["weights"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
    do {
        Memory.cacheLimit = 1 << 30
        let surrogate = try Surrogate(url: url)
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
