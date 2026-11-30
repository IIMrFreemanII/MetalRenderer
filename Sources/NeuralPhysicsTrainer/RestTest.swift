import Foundation
import simd
import EngineCore
import Physics
import NeuralPhysics

/// The rest test: a pile the solver has put to sleep (an episode's last row, most of its bodies asleep), woken where it
/// lies with its velocities zeroed and the grab let go, then stepped for a while. Nothing should move: the solver's
/// pile goes back to sleep after its half second, where it lay. A rollout from a drop parts from its episode by chaos
/// after about 60 steps, so "asleep in the real row" there is a loose measure of rest; here the answer is known.
/// It's what the app's piles go through: a shot or a grab wakes bodies at rest around it.
struct RestResult: Codable {
    var episodes = 0
    /// Episodes left out: fewer than `minAsleep` of their bodies asleep at the end.
    var skipped = 0
    var bodies = 0
    var steps = 0
    /// Mean step speed of the bodies (mm/s): over every step, on the first, and over the last second.
    var meanSpeed = 0.0
    var firstSpeed = 0.0
    var lateSpeed = 0.0
    /// Of the awake body-steps after the first half second: the share whose move is faster than the sleep speed, and
    /// whose turn moves its mass faster than the sleep turn (each one restarts the body's still time).
    var fastShare = 0.0
    var turningShare = 0.0
    /// The share of the bodies asleep after each second.
    var asleep: [Double] = []
    /// How far they went from where they lay (mm), at the end: the mean, and the largest.
    var drift = 0.0
    var maxDrift = 0.0
}

/// An episode for the rest test.
struct RestEntry {
    let spec: PileSpec
    let episode: Episode
    let constants: [BodyConstants]
}

/// The rest test of `surrogate` (nil: the solver, the reference) on `entries`, `steps` steps each.
func restTest(_ entries: [RestEntry], surrogate: Surrogate?, steps: Int = 180, minAsleep: Double = 0.75) -> RestResult {
    var r = RestResult()
    r.steps = steps
    let dt = PhysicsWorld.stepLength, perSecond = Int((1 / dt).rounded()), settle = perSecond / 2
    let seconds = steps / perSecond
    var asleepCounts = [Double](repeating: 0, count: seconds)
    var speedSum = 0.0, speedRows = 0, firstSum = 0.0, lateSum = 0.0, lateRows = 0
    var awakeRows = 0, fast = 0, turning = 0, driftSum = 0.0
    for entry in entries {
        let e = entry.episode, B = e.bodyCount, row = e.steps - 1
        let world = PileScene.world(entry.spec)
        StepContacts.load(e, row: row, into: world)
        let enabled = (0..<B).filter { world.bodies[$0].info.y & PhysicsWorld.disabledBit == 0 }
        let sleeping = enabled.filter { world.bodies[$0].info.y & PhysicsWorld.asleep != 0 }.count
        guard !enabled.isEmpty, Double(sleeping) >= minAsleep * Double(enabled.count) else { r.skipped += 1; continue }
        for i in 0..<B {
            world.bodies[i].info.y &= ~PhysicsWorld.asleep
            world.bodies[i].velocity = SIMD4(.zero, world.bodies[i].velocity.w)
            world.bodies[i].angular = SIMD4(.zero, world.bodies[i].angular.w)
            world.bodies[i].prevPosition = SIMD4(PhysicsMath.xyz(world.bodies[i].position), 0)
            world.bodies[i].prevRotation = world.bodies[i].rotation
        }
        world.grab.target.w = 0
        world.broadEpoch = -1
        world.narrowEpoch = -1
        world.stepIndex = row
        if let surrogate { world.use(NeuralStepper(surrogate: surrogate, world: world, constants: entry.constants)) }
        let start = enabled.map { PhysicsMath.xyz(world.bodies[$0].position) }
        var before = enabled.map { SIMD8(lowHalf: world.bodies[$0].position, highHalf: world.bodies[$0].rotation) }
        let p = world.params
        for s in 1...steps {
            world.step()
            for (j, i) in enabled.enumerated() {
                let b = world.bodies[i]
                let m = PhysicsWorld.motion(b, before[j], dt)
                before[j] = SIMD8(lowHalf: b.position, highHalf: b.rotation)
                let speed = 1000 * Double(m.x)
                speedSum += speed
                speedRows += 1
                if s == 1 { firstSum += speed }
                if s > steps - perSecond { lateSum += speed; lateRows += 1 }
                if s > settle && b.info.y & PhysicsWorld.asleep == 0 {
                    awakeRows += 1
                    if m.x > p.sleep.x { fast += 1 }
                    if m.y > p.sleep.y { turning += 1 }
                }
            }
            if s % perSecond == 0 && s / perSecond <= seconds {
                let n = enabled.filter { world.bodies[$0].info.y & PhysicsWorld.asleep != 0 }.count
                asleepCounts[s / perSecond - 1] += Double(n)
            }
        }
        for (j, i) in enabled.enumerated() {
            let d = 1000 * Double(length(PhysicsMath.xyz(world.bodies[i].position) - start[j]))
            driftSum += d
            r.maxDrift = max(r.maxDrift, d)
        }
        r.episodes += 1
        r.bodies += enabled.count
    }
    let n = Double(max(r.bodies, 1))
    r.meanSpeed = speedSum / Double(max(speedRows, 1))
    r.firstSpeed = firstSum / n
    r.lateSpeed = lateSum / Double(max(lateRows, 1))
    r.fastShare = Double(fast) / Double(max(awakeRows, 1))
    r.turningShare = Double(turning) / Double(max(awakeRows, 1))
    r.asleep = asleepCounts.map { $0 / n }
    r.drift = driftSum / n
    return r
}

extension RestResult {
    /// One line of it.
    var line: String {
        String(format: "rest: %d episodes (%d skipped), %d bodies: speed %.1f mm/s (first step %.1f, last second %.1f), awake ones too fast %.1f%%, turning %.1f%%; asleep after each second %@; drift %.1f mm (largest %.0f)",
               episodes, skipped, bodies, meanSpeed, firstSpeed, lateSpeed, 100 * fastShare, 100 * turningShare,
               asleep.map { String(format: "%.0f%%", 100 * $0) }.joined(separator: " "), drift, maxDrift)
    }
}

/// `rest <run>`: the rest test alone, quick (`eval` runs it too).
func rest(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let runName = options.positional.first else {
        print("usage: rest <run>|solver [--step S] [--data <dataset>] [--split test|val|train] [--episodes N] [--steps N] [--precision P] [--root DIR] [--runs-root DIR]")
        return 2
    }
    do {
        var surrogate: Surrogate?
        var data = options.values["data"] ?? "piles-1", root = options.values["root"]
        if runName != "solver" {
            let run = RunFolder(name: runName, runsRoot: options.values["runs-root"])
            let config = try run.readConfig()
            data = options.values["data"] ?? config.data
            root = root ?? config.root
            var loaded = try LoadedSurrogate(run: run, step: options.values["step"].flatMap { Int($0) })
            try loaded.use(options)
            surrogate = loaded.surrogate
        }
        let dataset = try Dataset.open(root: URL(fileURLWithPath: ((root ?? Dataset.defaultRoot(name: data).path) as NSString).expandingTildeInPath))
        let split: DatasetSplit = switch options.values["split"] { case "val": .val; case "train": .train; default: .test }
        let count = options.values["episodes"].flatMap { Int($0) } ?? 40
        let entries = try dataset.seeds(split: split).prefix(count).map {
            RestEntry(spec: PileScene.spec(seed: $0, far: false), episode: try dataset.read(seed: $0), constants: try dataset.constants(seed: $0, far: false))
        }
        let t0 = Date()
        let result = restTest(entries, surrogate: surrogate, steps: options.values["steps"].flatMap { Int($0) } ?? 180)
        print(result.line + String(format: "  (%.1f s)", Date().timeIntervalSince(t0)))
        return 0
    } catch {
        print("rest: \(error)")
        return 1
    }
}
