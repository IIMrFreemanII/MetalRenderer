import Foundation
import EngineCore
import MLX
import NeuralPhysics
import Physics
import simd

/// `explosions <run> [--nudges K] [--module] [--set usual|far] [--batch G] [--step S] [--runs-root DIR]`: how often a run's rollouts
/// explode from row 0, as a rate and not one sample. A drop is chaotic: a difference in the last bits (another forward
/// of the same network, `GNNInference` against the module) gives another pile within 60 steps, and whether one body
/// of it flies off is another draw. So each test pile (100) and far pile (20) is rolled out 600 steps K times: as
/// recorded, then K - 1 times with every body nudged 0.1 mm (seeded directions, as eval's chaos floor). A rollout
/// explodes by eval's rule: a body faster than the top speed, or out of bounds, where the solver's isn't.
/// `--module` steps with training's forward instead of `GNNInference`'s.
func explosionCheck(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["module"])
    guard let runName = options.positional.first else {
        print("usage: explosions <run> [--nudges K] [--module] [--set usual|far] [--batch G] [--step S] [--runs-root DIR]")
        return 2
    }
    let K = max(options.values["nudges"].flatMap { Int($0) } ?? 4, 1)
    let G = max(options.values["batch"].flatMap { Int($0) } ?? 32, 1)
    do {
        Memory.cacheLimit = 1 << 30
        let folder = RunFolder(name: runName, runsRoot: options.values["runs-root"])
        let config = try folder.readConfig()
        var run = try LoadedSurrogate(run: folder, step: options.values["step"].flatMap { Int($0) })
        try run.use(options)
        let loaded = run.surrogate
        let surrogate = options.flags.contains("module") ? loaded.steppingTheModule() : loaded
        let rootPath = options.values["root"] ?? config.root
        let root = rootPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? Dataset.defaultRoot(name: config.data)
        let dataset = try Dataset.open(root: root)
        let sets: [(name: String, far: Bool, seeds: [UInt64])] = [
            ("usual", false, dataset.seeds(split: .test, far: false)), ("far", true, dataset.seeds(split: nil, far: true)),
        ]
        let forward = options.flags.contains("module") ? "the module's forward" : "GNNInference, \(try precision(options)?.rawValue ?? "float32")"
        print("explosions \(runName) (\(forward)): \(K) rollouts a pile")
        let top = PhysicsWorld.topSpeed, disabled = PhysicsWorld.disabledBit
        func inside(_ x: SIMD3<Float>) -> Bool { x.x > -60 && x.x < 60 && x.z > -60 && x.z < 60 && x.y > -5 && x.y < 60 }
        let only = options.values["set"]
        for set in sets where !set.seeds.isEmpty && (only == nil || only == set.name) {
            let items = set.seeds.flatMap { seed in (0..<K).map { (seed, $0) } }
            var exploded: [String] = []
            var start = 0
            let t0 = Date()
            while start < items.count {
                let batch = Array(items[start..<min(start + G, items.count)])
                start += G
                let preps = try batch.map { try Prep(dataset: dataset, seed: $0.0, far: set.far, contacts: surrogate.contacts) }
                let rollout = Rollout(network: surrogate.network, normaliser: surrogate.normaliser, contacts: surrogate.contacts)
                for (k, p) in preps.enumerated() {
                    rollout.add(spec: p.spec, world: p.world, constants: p.constants, episode: p.episode, motion: p.motion, row: 0)
                    let nudge = batch[k].1
                    guard nudge > 0 else { continue }
                    var rng = SplitMix64(seed: p.spec.seed &* 0x9E3779B97F4A7C15 &+ UInt64(nudge))
                    let B = p.episode.bodyCount
                    for i in 0..<B where p.episode.flags[i] & disabled == 0 {
                        var d = SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1))
                        while simd_length_squared(d) < 1e-4 { d = SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1)) }
                        p.world.bodies[i].position += SIMD4(simd_normalize(d) * 1e-4, 0)
                    }
                }
                let which = Array(preps.indices)
                var boom = [Int?](repeating: nil, count: preps.count)
                for row in 1..<600 {
                    rollout.step(which)
                    for (k, p) in preps.enumerated() where boom[k] == nil {
                        let B = p.episode.bodyCount, u = rollout.tracks[k].window.motion.u, bodies = rollout.tracks[k].world.bodies
                        if rollout.tracks[k].failures > 0 { boom[k] = row; continue }
                        for i in 0..<B where p.episode.flags[row * B + i] & disabled == 0 {
                            let o = (2 * B + i) * 6, ot = (row * B + i) * 6, s = p.episode.stateIndex(row, i)
                            let speed = simd_length(SIMD3(u[o], u[o + 1], u[o + 2]))
                            let real = simd_length(SIMD3(p.motion.u[ot], p.motion.u[ot + 1], p.motion.u[ot + 2]))
                            let x = PhysicsMath.xyz(bodies[i].position)
                            let xt = SIMD3(p.episode.state[s], p.episode.state[s + 1], p.episode.state[s + 2])
                            if (!(speed <= top) && real <= top) || (!inside(x) && inside(xt)) { boom[k] = row; break }
                        }
                    }
                }
                for (k, row) in boom.enumerated() {
                    if let row { exploded.append("\(batch[k].0)/\(batch[k].1)@\(row)") }
                }
            }
            print(String(format: "%@: %d of %d rollouts exploded (%.1f%%) in %.0f s: %@", set.name, exploded.count, items.count,
                         100 * Double(exploded.count) / Double(items.count), Date().timeIntervalSince(t0),
                         exploded.isEmpty ? "-" : exploded.joined(separator: " ")))
        }
        return 0
    } catch {
        print("explosions: \(error)")
        return 1
    }
}
