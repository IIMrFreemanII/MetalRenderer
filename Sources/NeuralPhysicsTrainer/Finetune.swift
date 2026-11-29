import Foundation
import simd
import MLX
import MLXNN
import MLXOptimizers
import EngineCore
import Physics
import NeuralPhysics

nonisolated(unsafe) private var finetuneStop: Int32 = 0

/// What a fine-tuning run is told to do (`finetune.json` in its folder; `config.json` is its source's, for `eval`).
struct FinetuneConfig: Codable {
    var from = ""
    var fromStep = 0
    var data = ""
    var steps = 10_000
    var graphs = 16
    var lr: Float = 3e-5
    var lrEnd: Float = 1e-6
    /// The deepest unroll at the run's start and at its end (each item unrolls 0...depth steps first).
    var depthStart = 4
    var depthEnd = 16
    var huber: Float = 1
    /// The penetration penalty's weight, and the overlap it allows (m).
    var penetration: Float = 0.1
    var tolerance: Float = 0.003
    /// Bodies further than this times their radius from their true pose are left out of the loss.
    var drift: Float = 0.5
    /// Rest (the rest test's jitter: RestTest.swift). The share of items that are rest items: a settled row of the
    /// episode's last `restRows`, its sleepers woken where they lie, velocities zeroed (as a shot or a grab wakes its
    /// neighbours).
    var restShare: Float = 0
    var restRows = 150
    /// The loss's weight on bodies asleep in the episode's next row (at rest in truth, in any item): their errors of a
    /// few cm/s are a few % of the targets' spread, and nothing in the loss otherwise.
    var restWeight: Float = 1
    /// Their targets: "correct" (back to their true pose in one step, as every body's) or "stop" (no velocity: a body
    /// at rest a mm or a degree from where the solver left it should stay, not snap back, which a degree's turn at
    /// 60 steps a second does at 1 rad/s).
    var restTargets = "correct"
    /// Episodes (with their worlds) held to draw from, and how often one is swapped for another.
    var pool = 32
    var swapEvery = 4
    var valEvery = 500
    var checkpointEvery = 1000
    var seed: UInt64 = 7
    var root: String? = nil
    var runsRoot: String? = nil
    /// Where the network's edges come from (its source run's).
    var contacts: ContactSource? = nil
}

/// `finetune <run> --from <run>`: rollout fine-tuning by the pushforward trick (Brandstetter et al. 2022). Each item
/// is a random row of a training episode, unrolled k ∈ 0...depth steps by the network itself (Rollout.swift, no
/// gradient); then one step is trained from where that left the bodies, toward the episode's true next row
/// (`Rollout.correctiveTargets`), with a penalty on the overlap the predicted step makes. The depth grows over the run.
/// The network learns to step back from its own errors, which noise of a fixed size only imitates.
func finetune(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let runName = options.positional.first, let from = options.values["from"] else {
        print("usage: finetune <run> --from <run> [--from-step S] [--steps N] [--graphs N] [--lr R] [--lr-end R] [--depth-start K] [--depth-end K]")
        print("                [--huber D] [--penetration W] [--tolerance M] [--drift F] [--pool P] [--swap-every N] [--val-every N]")
        print("                [--rest-share F] [--rest-rows N] [--rest-weight W] [--rest-targets correct|stop]")
        print("                [--checkpoint-every N] [--seed S] [--data <dataset>] [--contacts narrow|probe] [--root DIR] [--runs-root DIR]")
        return 2
    }
    func number<T: LosslessStringConvertible>(_ key: String, _ fallback: T) -> T { options.values[key].flatMap { T($0) } ?? fallback }
    var config = FinetuneConfig()
    config.from = from
    config.runsRoot = options.values["runs-root"]
    let source = RunFolder(name: from, runsRoot: config.runsRoot)
    do {
        let sourceConfig = try source.readConfig()
        if let c = options.values["contacts"] {
            guard let requested = ContactSource(rawValue: c) else { print("finetune: --contacts is narrow or probe"); return 2 }
            guard requested == sourceConfig.source else {
                print("finetune: --contacts \(c) differs from run \(from)'s (\(sourceConfig.source.rawValue)): a fine-tuning keeps the run's contacts")
                return 2
            }
        }
        config.contacts = sourceConfig.source
        config.data = options.values["data"] ?? sourceConfig.data
        config.root = options.values["root"] ?? sourceConfig.root
        config.steps = number("steps", config.steps)
        config.graphs = number("graphs", config.graphs)
        config.lr = number("lr", config.lr)
        config.lrEnd = number("lr-end", config.lrEnd)
        config.depthStart = number("depth-start", config.depthStart)
        config.depthEnd = number("depth-end", config.depthEnd)
        config.huber = number("huber", config.huber)
        config.penetration = number("penetration", config.penetration)
        config.tolerance = number("tolerance", config.tolerance)
        config.drift = number("drift", config.drift)
        config.restShare = number("rest-share", config.restShare)
        config.restRows = number("rest-rows", config.restRows)
        config.restWeight = number("rest-weight", config.restWeight)
        config.restTargets = options.values["rest-targets"] ?? config.restTargets
        guard ["correct", "stop"].contains(config.restTargets) else { print("finetune: --rest-targets correct|stop"); return 2 }
        config.pool = number("pool", config.pool)
        config.swapEvery = number("swap-every", config.swapEvery)
        config.valEvery = number("val-every", config.valEvery)
        config.checkpointEvery = number("checkpoint-every", config.checkpointEvery)
        config.seed = number("seed", config.seed)
        let surrogate = try LoadedSurrogate(run: source, step: options.values["from-step"].flatMap { Int($0) })
        config.fromStep = surrogate.step
        let folder = RunFolder(name: runName, runsRoot: config.runsRoot)
        try folder.create()
        var copied = sourceConfig
        copied.from = from
        try folder.write(copied)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: folder.url.appendingPathComponent("finetune.json"), options: .atomic)
        try folder.write(surrogate.normaliser)
        switch surrogate.kind {
        case .gnn: return try finetuneRun(surrogate.module as! ContactGNN, surrogate, config, folder)
        case .mlp: return try finetuneRun(surrogate.module as! NeighbourMLP, surrogate, config, folder)
        }
    } catch {
        print("finetune: \(error)")
        return 1
    }
}

/// An episode held for fine-tuning, with the world it is unrolled in.
private final class PoolEntry: @unchecked Sendable {
    let seed: UInt64
    let spec: PileSpec
    let world: PhysicsWorld
    let episode: Episode
    let motion: EpisodeMotion
    let constants: [BodyConstants]

    init(_ dataset: Dataset, seed: UInt64) throws {
        self.seed = seed
        spec = PileScene.spec(seed: seed, far: false)
        episode = try dataset.read(seed: seed)
        motion = EpisodeMotion(episode)
        constants = try dataset.constants(seed: seed, far: false)
        world = PileScene.world(spec)
    }
}

/// The next episode for the pool, made on another thread while training goes on (a world takes 50 ms or more).
private final class Prefetch: @unchecked Sendable {
    private let lock = NSLock()
    private var ready: PoolEntry?
    private var busy = false
    private let queue = DispatchQueue(label: "finetune.prefetch")

    func take() -> PoolEntry? {
        lock.lock(); defer { lock.unlock() }
        let r = ready
        ready = nil
        return r
    }

    func start(_ dataset: Dataset, seed: UInt64) {
        lock.lock()
        guard !busy && ready == nil else { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async {
            let entry = try? PoolEntry(dataset, seed: seed)
            self.lock.lock()
            self.ready = entry
            self.busy = false
            self.lock.unlock()
        }
    }
}

private func finetuneRun<M: Module & SurrogateNetwork>(_ model: M, _ surrogate: LoadedSurrogate, _ config: FinetuneConfig,
                                                      _ folder: RunFolder) throws -> Int32 {
    let dataset = try Dataset.open(root: URL(fileURLWithPath: ((config.root ?? Dataset.defaultRoot(name: config.data).path) as NSString).expandingTildeInPath))
    Memory.cacheLimit = 1 << 30
    let normaliser = surrogate.normaliser
    let seeds = dataset.seeds(split: .train)
    guard seeds.count >= config.pool, config.graphs <= config.pool else {
        print("finetune: \(seeds.count) training episodes, a pool of \(config.pool) and \(config.graphs) graphs a step")
        return 1
    }
    var rng = SplitMix64(seed: config.seed)
    let t0 = Date()
    var poolSeeds: [UInt64] = []
    while poolSeeds.count < config.pool {
        let s = seeds[rng.int(seeds.count)]
        if !poolSeeds.contains(s) { poolSeeds.append(s) }
    }
    var pool: [PoolEntry] = try poolSeeds.map { try PoolEntry(dataset, seed: $0) }
    print(String(format: "pool of %d episodes in %.1f s", pool.count, Date().timeIntervalSince(t0)))
    let prefetch = Prefetch()
    func nextSeed() -> UInt64 {
        var s: UInt64
        repeat { s = seeds[rng.int(seeds.count)] } while pool.contains { $0.seed == s }
        return s
    }
    prefetch.start(dataset, seed: nextSeed())

    // Validation: 8 fixed episodes of the val split. From row 0 (the drop) its error after 10 steps; past about 60
    // steps a drop is chaos (the solver nudged 0.1 mm is as far off: `eval`'s floor). From row 300 (a settled pile)
    // its error after 60 and 120 steps: the creep and jitter the fine-tuning is for. Mean position error over the
    // bodies' radii.
    let valSeeds = Array(dataset.seeds(split: .val).prefix(8))
    var valEntries: [PoolEntry] = []
    for s in valSeeds { valEntries.append(try PoolEntry(dataset, seed: s)) }
    let valWorlds2: [PhysicsWorld] = valEntries.map { PileScene.world($0.spec) }   // (the row-300 tracks')
    let validationRollout = Rollout(network: model, normaliser: normaliser, contacts: config.contacts ?? .narrow)
    let restEntries = try dataset.seeds(split: .val).prefix(24).map {
        RestEntry(spec: PileScene.spec(seed: $0, far: false), episode: try dataset.read(seed: $0), constants: try dataset.constants(seed: $0, far: false))
    }
    func validate(_ step: Int) {
        let t = Date()
        validationRollout.removeAll()
        var sources: [(PoolEntry, Int)] = []
        for (v, e) in valEntries.enumerated() {
            for (row, world) in [(0, e.world), (300, valWorlds2[v])] where row + 120 <= e.episode.steps {
                validationRollout.add(spec: e.spec, world: world, constants: e.constants, episode: e.episode, motion: e.motion, row: row)
                sources.append((e, row))
            }
        }
        func error(row wanted: Int, after d: Int) -> Double {
            var sum: Double = 0, tracks = 0
            for (k, (e, row)) in sources.enumerated() where row == wanted {
                let world = validationRollout.tracks[k].world, B = e.episode.bodyCount
                var trackSum: Double = 0, n = 0
                for i in 0..<B where e.episode.flags[(row + d) * B + i] & PhysicsWorld.disabledBit == 0 {
                    let s = e.episode.stateIndex(row + d, i)
                    let real = SIMD3(e.episode.state[s], e.episode.state[s + 1], e.episode.state[s + 2])
                    trackSum += Double(length(PhysicsMath.xyz(world.bodies[i].position) - real) / max(e.constants[i].radius, 1e-3))
                    n += 1
                }
                sum += trackSum / Double(max(n, 1))
                tracks += 1
            }
            return sum / Double(max(tracks, 1))
        }
        var drop10 = 0.0, rest60 = 0.0, rest120 = 0.0
        for d in 1...120 {
            validationRollout.step(d <= 10 ? Array(sources.indices) : sources.indices.filter { sources[$0].1 != 0 })
            if d == 10 { drop10 = error(row: 0, after: 10) }
            if d == 60 { rest60 = error(row: 300, after: 60) }
            if d == 120 { rest120 = error(row: 300, after: 120) }
        }
        // (The rest test on the val split's settled piles, 2 s: the network as it is now.)
        let rest = restTest(restEntries, surrogate: Surrogate(model, kind: surrogate.kind, normaliser: normaliser, contacts: config.contacts ?? .narrow), steps: 120)
        print(String(format: "step %d  val error/radius  drop 10 steps %.4f  settled 60 steps %.4f  120 steps %.4f  rest: speed %.1f mm/s, turning %.1f%%, asleep at 2 s %.1f%%, drift %.1f mm  (%.1f s)",
                     step, drop10, rest60, rest120, rest.meanSpeed, 100 * rest.turningShare, 100 * (rest.asleep.last ?? 0), rest.drift,
                     Date().timeIntervalSince(t)))
        folder.appendLog(["step": step, "valDrop10": drop10, "valRest60": rest60, "valRest120": rest120, "restSpeed": rest.meanSpeed,
                          "restTurning": rest.turningShare, "restAsleep": rest.asleep.last ?? 0, "restDrift": rest.drift])
    }

    // The loss: the one-step Huber loss on the corrective targets, plus the penetration penalty.
    let dt = PhysicsWorld.stepLength
    let nodeMean = MLXArray(Array(normaliser.nodeMean[0..<6]), [1, 6]), nodeStd = MLXArray(Array(normaliser.nodeStd[0..<6]), [1, 6])
    let edgeMean = MLXArray(normaliser.edgeMean, [1, FeatureLayout.edge]), edgeStd = MLXArray(normaliser.edgeStd, [1, FeatureLayout.edge])
    func penetration(_ out: MLXArray, _ g: GraphTensors) -> MLXArray {
        let E = g.edgeCount
        guard E > 0, let radii = g.radii else { return MLXArray(Float(0)) }
        let raw = g.edges[0..<E] * edgeStd + edgeMean
        let sep = raw[0..., 4], n = raw[0..., 5..<8], rr = raw[0..., 8..<11], rs = raw[0..., 11..<14]
        let isBody = (raw[0..., 18] .< 0.5).asType(.float32)
        let next = g.nodes[0..., 0..<6] * nodeStd + nodeMean + normaliser.targets(out)   // (u + Δ; angular ones x r)
        let v = next[0..., 0..<3], w = next[0..., 3..<6] / radii
        let vr = v[g.receivers] + cross3(w[g.receivers], rr)
        let vs = v[g.senders] + cross3(w[g.senders], rs)
        let gap = sep + dt * (n * (vr - vs * isBody.expandedDimensions(axis: -1))).sum(axis: -1)
        // Only overlap deeper than the step started with: the piles' own drops overlap up to 30 cm for a while (the
        // solver pushes them apart over steps), and the true motion's gaps predicted this way are within a mm of the
        // next step's (sign checked against the contacts found there). Squared up to the tolerance, then linear.
        let excess = maximum(-gap - maximum(-sep, 0) - config.tolerance, 0) / config.tolerance
        let cost = MLX.where(excess .< 1, excess * excess, 2 * excess - 1)
        let weight = g.moving.squeezed(axis: -1)[g.receivers]
        return (weight * cost).sum() / maximum(g.moving.sum(), 1)
    }
    // (Each moving body's weight: `restWeight` for one at rest in truth, else 1; over the moving bodies' count, so
    // the rest weight adds to the loss rather than taking from the rest.)
    func huberLoss(_ out: MLXArray, _ g: GraphTensors, _ weights: MLXArray) -> MLXArray {
        let a = abs(out - g.targets), delta = config.huber
        let h = MLX.where(a .< delta, 0.5 * a * a, delta * (a - 0.5 * delta))
        return (weights * h).sum() / maximum(g.moving.sum() * Float(FeatureLayout.target), 1)
    }
    let lossAndGrad = valueAndGrad(model: model) { (m: M, x: [MLXArray]) -> [MLXArray] in
        let g = finetuneTensors(x)
        let out = m(g)
        let h = huberLoss(out, g, x[10]), p = penetration(out, g)
        return [h + config.penetration * p, h, p]
    }

    let optimizer = Adam(learningRate: config.lr)
    let rollout = Rollout(network: model, normaliser: normaliser, contacts: config.contacts ?? .narrow)
    signal(SIGINT) { _ in finetuneStop = 1 }
    signal(SIGTERM) { _ in finetuneStop = 1 }
    print("run \(folder.name): fine-tuning \(surrogate.kind.rawValue) from \(config.from) at step \(config.fromStep), \(config.steps) steps, depth \(config.depthStart) to \(config.depthEnd)")
    validate(0)

    var window = (loss: Float(0), huber: Float(0), penetration: Float(0), count: 0, dropped: 0, bodies: 0, depth: 0, resting: 0, restItems: 0)
    var windowStart = Date(), rolloutSeconds = 0.0, trainSeconds = 0.0
    var lastTiming = rollout.timing
    var step = 0, lastValidated = 0
    var checkedTargets = false
    while step < config.steps && finetuneStop == 0 {
        let progress = Float(step) / Float(max(config.steps - 1, 1))
        let depth = Int((Float(config.depthStart) + progress * Float(config.depthEnd - config.depthStart)).rounded())
        let lr = config.lrEnd + 0.5 * (config.lr - config.lrEnd) * (1 + cos(Float.pi * Float(step) / Float(max(config.steps, 1))))

        // The items: distinct episodes of the pool, each a row and an unroll depth.
        let r0 = Date()
        var chosen: [Int] = []
        while chosen.count < config.graphs {
            let p = rng.int(pool.count)
            if !chosen.contains(p) { chosen.append(p) }
        }
        rollout.removeAll()
        var depths: [Int] = []
        for p in chosen {
            let e = pool[p], k = rng.int(depth + 1)
            // (No draw without rest items: the runs before them keep their sequence.)
            let restItem = config.restShare > 0 && rng.next() < config.restShare
            let row: Int
            if restItem {
                let lo = max(e.episode.steps - config.restRows - k - 1, 0)
                row = lo + rng.int(max(e.episode.steps - k - lo, 1))   // (in the last rows; row + k + 1 <= steps)
                window.restItems += 1
            } else {
                row = rng.int(max(e.episode.steps - k, 1))   // (row + k + 1 <= steps)
            }
            rollout.add(spec: e.spec, world: e.world, constants: e.constants, episode: e.episode, motion: e.motion, row: row, wake: restItem)
            depths.append(k)
        }
        for d in 0..<(depths.max() ?? 0) {
            rollout.step(depths.indices.filter { depths[$0] > d })
        }
        let all = Array(depths.indices)
        rollout.begin(all)
        var drifts: [[Float]] = [], resting: [[Bool]] = []
        for (j, p) in chosen.enumerated() {
            var (targets, drift) = rollout.correctiveTargets(j, toward: pool[p].episode)
            // (At rest in truth: asleep in the episode's next row.)
            let e = pool[p].episode, B = e.bodyCount, next = rollout.tracks[j].row + 1
            let atRest = (0..<B).map { e.flags[next * B + $0] & PhysicsWorld.asleep != 0 }
            if config.restTargets == "stop" {
                for i in 0..<B where atRest[i] {
                    let (u, w) = rollout.tracks[j].velocity(i)
                    for c in 0..<3 { targets[i * 6 + c] = -u[c]; targets[i * 6 + 3 + c] = -w[c] }
                }
            }
            rollout.setTargets(j, targets)
            drifts.append(drift)
            resting.append(atRest)
        }
        var batch = rollout.graphs(all)
        var weights = [Float](repeating: 0, count: batch.moving.count)
        for (j, p) in chosen.enumerated() {
            let base = Int(batch.nodeStarts[j]), constants = pool[p].constants
            for i in 0..<constants.count where batch.moving[base + i] > 0 {
                window.bodies += 1
                if drifts[j][i] > config.drift * max(constants[i].radius, 0.01) {
                    batch.moving[base + i] = 0
                    window.dropped += 1
                    continue
                }
                if resting[j][i] { window.resting += 1 }
                weights[base + i] = resting[j][i] ? config.restWeight : 1
            }
        }
        window.depth += depths.reduce(0, +)
        let g = normaliser.tensors(batch)
        let weightArray = MLXArray(weights, [weights.count, 1])
        let r1 = Date()
        rolloutSeconds += r1.timeIntervalSince(r0)

        if !checkedTargets {
            // (What the penalty makes of the targets themselves, the true motion where depth 0: near 0 if its
            // tolerance is right.)
            let p = penetration(g.targets, g)
            eval(p)
            print(String(format: "penetration penalty of the targets: %.5f", p.item(Float.self)))
            checkedTargets = true
        }
        let (values, gradients) = lossAndGrad(model, finetuneArrays(g) + [weightArray])
        let (clipped, _) = clipGradNorm(gradients: gradients, maxNorm: 1)
        optimizer.learningRate = lr
        optimizer.update(model: model, gradients: clipped)
        eval(model, optimizer, values[0], values[1], values[2])
        window.loss += values[0].item(Float.self)
        window.huber += values[1].item(Float.self)
        window.penetration += values[2].item(Float.self)
        window.count += 1
        trainSeconds += Date().timeIntervalSince(r1)
        step += 1

        if step % config.swapEvery == 0, let entry = prefetch.take() {
            pool[rng.int(pool.count)] = entry
            prefetch.start(dataset, seed: nextSeed())
        }
        if step % 50 == 0 || step == config.steps {
            let seconds = Date().timeIntervalSince(windowStart), n = Double(window.count)
            let t = rollout.timing
            let physics = (t.physics - lastTiming.physics) * 1000 / n, features = (t.features - lastTiming.features) * 1000 / n
            let network = (t.network - lastTiming.network) * 1000 / n
            lastTiming = t
            let active = Double(Memory.activeMemory) / 1e9, cached = Double(Memory.cacheMemory) / 1e9
            let loss = window.loss / Float(n), huber = window.huber / Float(n), pen = window.penetration / Float(n)
            let dropped = Double(window.dropped) / Double(max(window.bodies, 1))
            let resting = Double(window.resting) / Double(max(window.bodies - window.dropped, 1))
            let restItems = Double(window.restItems) / (n * Double(config.graphs))
            print(String(format: "step %d  loss %.5f  huber %.5f  penetration %.5f  depth %d (mean %.1f)  dropped %.1f%%  at rest %.0f%% (rest items %.0f%%)  lr %.2e  %.0f ms/step (rollout %.0f: physics %.0f features %.0f network %.0f; train %.0f)  mlx %.1f + %.1f GB",
                         step, loss, huber, pen, depth, Double(window.depth) / (n * Double(config.graphs)), 100 * dropped, 100 * resting, 100 * restItems,
                         lr, seconds * 1000 / n, rolloutSeconds * 1000 / n, physics, features, network, trainSeconds * 1000 / n, active, cached))
            if !loss.isFinite { print("warning: the loss isn't finite") }
            if active + cached > 12 { print(String(format: "warning: mlx memory %.1f GB", active + cached)) }
            folder.appendLog(["step": step, "loss": loss, "huber": huber, "penetration": pen, "depth": depth, "dropped": dropped, "lr": lr,
                              "msPerStep": seconds * 1000 / n, "activeGB": active, "cachedGB": cached])
            window = (0, 0, 0, 0, 0, 0, 0, 0, 0)
            windowStart = Date()
            rolloutSeconds = 0
            trainSeconds = 0
        }
        if config.valEvery > 0 && step % config.valEvery == 0 {
            validate(step)
            lastValidated = step
            windowStart = Date()
        }
        if config.checkpointEvery > 0 && step % config.checkpointEvery == 0 {
            try folder.saveCheckpoint(step: step, model: model, kind: surrogate.kind, networkConfig: surrogate.configJSON,
                                      normaliser: surrogate.normaliserJSON, contacts: config.contacts ?? .narrow,
                                      optimizer: optimizer.state())
        }
    }
    if lastValidated != step { validate(step) }
    try folder.saveCheckpoint(step: step, model: model, kind: surrogate.kind, networkConfig: surrogate.configJSON,
                              normaliser: surrogate.normaliserJSON, contacts: config.contacts ?? .narrow,
                                      optimizer: optimizer.state())
    print(finetuneStop != 0 ? "stopped at step \(step), checkpoint written" : "done at step \(step), checkpoint written")
    return 0
}

/// a x b per row ([n, 3]).
private func cross3(_ a: MLXArray, _ b: MLXArray) -> MLXArray {
    let ax = a[0..., 0], ay = a[0..., 1], az = a[0..., 2], bx = b[0..., 0], by = b[0..., 1], bz = b[0..., 2]
    return stacked([ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx], axis: -1)
}

private func finetuneArrays(_ g: GraphTensors) -> [MLXArray] {
    [g.nodes, g.edges, g.senders, g.receivers, g.neighbours, g.neighbourMask, g.moving, g.targets, g.radii ?? MLXArray.zeros([g.nodeCount, 1]), g.incoming!]
}

private func finetuneTensors(_ x: [MLXArray]) -> GraphTensors {
    GraphTensors(nodes: x[0], edges: x[1], senders: x[2], receivers: x[3], neighbours: x[4], neighbourMask: x[5], moving: x[6], targets: x[7],
                 nodeCount: x[0].shape[0], edgeCount: x[1].shape[0] - 1, radii: x[8], incoming: x[9])
}
