import Foundation
import simd
import MLX
import EngineCore
import Physics
import NeuralPhysics

/// An episode ready to be rolled out: its recorded rows, motion, contacts, and a world built from its spec.
struct Prep {
    let spec: PileSpec
    let episode: Episode
    let motion: EpisodeMotion
    let constants: [BodyConstants]
    let contacts: StepContacts?
    let radius: [Float]
    let mass: [Float]
    let moments: [SIMD3<Float>]
    let world: PhysicsWorld

    init(dataset: Dataset, seed: UInt64, far: Bool, contacts source: ContactSource = .narrow) throws {
        spec = PileScene.spec(seed: seed, far: far)
        episode = try dataset.read(seed: seed)
        motion = EpisodeMotion(episode)
        constants = try dataset.constants(seed: seed, far: far)
        contacts = dataset.hasContacts(seed: seed, source: source) ? try dataset.readContacts(seed: seed, source: source) : nil
        radius = constants.map(\.radius)
        mass = constants.map { exp($0.logMass) }
        moments = constants.map { SIMD3(exp($0.logMoments.x), exp($0.logMoments.y), exp($0.logMoments.z)) }
        world = PileScene.world(spec)
        guard constants.count == episode.bodyCount, world.bodies.count == episode.bodyCount else {
            throw TrainerFailure("seed \(seed): \(constants.count) constants, \(world.bodies.count) bodies in the world, \(episode.bodyCount) in the episode")
        }
    }
}

/// One rollout's numbers for one episode.
private struct Acc {
    var position: [Double]
    var rotation: [Double]
    /// Per kg, both from the same start.
    var rolloutRise = -Double.infinity   // (the largest rise of the rollout's energy over its start)
    var realStart = 0.0
    var realEnd = 0.0
    var excessMax = -Double.infinity
    var excessEnd = 0.0
    var penSum = 0.0, penMax = 0.0, realPenSum = 0.0, realPenMax = 0.0, penSteps = 0
    var chamfer = Double.nan
    var exploded = false
    var firstRow = -1
    var failures = 0
    /// While a grab holds: the held point's distance from the grab's target (m), summed over the rows, in the rollout and
    /// in the episode (the solver's), and the rows.
    var grabGap = 0.0, realGrabGap = 0.0, grabRows = 0

    init(horizons: Int) {
        position = [Double](repeating: .nan, count: horizons)
        rotation = [Double](repeating: .nan, count: horizons)
    }
}

private struct JitterSums {
    var bodyRows = 0
    var speed = 0.0
    var asleep = 0
}

/// The energy of a body: kinetic (the rotational part in its body axes) plus potential, J.
@inline(__always)
private func bodyEnergy(mass: Float, moments: SIMD3<Float>, y: Float, q: SIMD4<Float>, u: SIMD3<Float>, w: SIMD3<Float>) -> Double {
    let wb = PhysicsMath.qrot(PhysicsMath.qconj(q), w)
    let kinetic = 0.5 * mass * simd_dot(u, u) + 0.5 * (moments * wb * wb).sum()
    return Double(kinetic + mass * 9.81 * y)
}

/// The angle between two rotations, degrees: 2 atan2(|vector part of q' q^-1|, |w|), as 2 acos(|q . q'|) but exact
/// near zero.
@inline(__always)
private func rotationError(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Double {
    let c = PhysicsMath.qconj(a)
    // b * conj(a), vector part and w
    let w = b.w * c.w - b.x * c.x - b.y * c.y - b.z * c.z
    let x = b.w * c.x + b.x * c.w + b.y * c.z - b.z * c.y
    let y = b.w * c.y - b.x * c.z + b.y * c.w + b.z * c.x
    let z = b.w * c.z + b.x * c.y - b.y * c.x + b.z * c.w
    return Double(2 * atan2((x * x + y * y + z * z).squareRoot(), abs(w))) * 180 / .pi
}

/// Rolls `preps` out from `row0` for `steps` steps, in lockstep, and measures every row against the episode's.
private func runRollout(_ preps: [Prep], _ rollout: Rollout, row0: Int, steps: Int, horizons: [Int], jitter: inout JitterSums, jitterOn: Bool) -> [Acc] {
    rollout.removeAll()
    for p in preps {
        rollout.add(spec: p.spec, world: p.world, constants: p.constants, episode: p.episode, motion: p.motion, row: row0)
    }
    let which = Array(preps.indices)
    var accs = preps.map { _ in Acc(horizons: horizons.count) }
    let top = PhysicsWorld.topSpeed
    let disabled = PhysicsWorld.disabledBit, asleep = PhysicsWorld.asleep

    // The start's energy (the rollout's is the real row's: it was set to it).
    for k in which {
        let p = preps[k], B = p.episode.bodyCount
        var e = 0.0, m = 0.0
        for i in 0..<B where p.episode.flags[row0 * B + i] & disabled == 0 {
            let s = p.episode.stateIndex(row0, i), o = (row0 * B + i) * 6
            let u = SIMD3(p.motion.u[o], p.motion.u[o + 1], p.motion.u[o + 2]), w = SIMD3(p.motion.u[o + 3], p.motion.u[o + 4], p.motion.u[o + 5])
            e += bodyEnergy(mass: p.mass[i], moments: p.moments[i], y: p.episode.state[s + 1],
                            q: SIMD4(p.episode.state[s + 3], p.episode.state[s + 4], p.episode.state[s + 5], p.episode.state[s + 6]), u: u, w: w)
            m += Double(p.mass[i])
        }
        accs[k].realStart = m > 0 ? e / m : 0
    }

    var centresR: [SIMD3<Float>] = [], centresT: [SIMD3<Float>] = []
    for n in 1...steps {
        rollout.step(which)
        let row = row0 + n
        let horizon = horizons.firstIndex(of: n)
        for k in which {
            let p = preps[k], B = p.episode.bodyCount
            let track = rollout.tracks[k]
            if track.failures > accs[k].failures {
                accs[k].failures = track.failures
                if !accs[k].exploded { accs[k].exploded = true; accs[k].firstRow = row }
            }
            var energyR = 0.0, energyT = 0.0, mass = 0.0, posSum = 0.0, rotSum = 0.0, enabled = 0, boom = false
            let last = n == steps
            if last { centresR.removeAll(keepingCapacity: true); centresT.removeAll(keepingCapacity: true) }
            var radiusSum = 0.0
            track.world.bodies.withUnsafeBufferPointer { bodies in
            track.window.motion.u.withUnsafeBufferPointer { ur in
            p.motion.u.withUnsafeBufferPointer { ut in
            p.episode.state.withUnsafeBufferPointer { st in
            p.episode.flags.withUnsafeBufferPointer { flags in
                for i in 0..<B {
                    let flag = flags[row * B + i]
                    if flag & disabled != 0 { continue }
                    enabled += 1
                    let b = bodies[i], s = (row * B + i) * Episode.stateWidth
                    let x = SIMD3(b.position.x, b.position.y, b.position.z), q = b.rotation
                    let xt = SIMD3(st[s], st[s + 1], st[s + 2]), qt = SIMD4(st[s + 3], st[s + 4], st[s + 5], st[s + 6])
                    let o = (2 * B + i) * 6, ot = (row * B + i) * 6
                    let u = SIMD3(ur[o], ur[o + 1], ur[o + 2]), w = SIMD3(ur[o + 3], ur[o + 4], ur[o + 5])
                    let ut3 = SIMD3(ut[ot], ut[ot + 1], ut[ot + 2]), wt = SIMD3(ut[ot + 3], ut[ot + 4], ut[ot + 5])
                    energyR += bodyEnergy(mass: p.mass[i], moments: p.moments[i], y: x.y, q: q, u: u, w: w)
                    energyT += bodyEnergy(mass: p.mass[i], moments: p.moments[i], y: xt.y, q: qt, u: ut3, w: wt)
                    mass += Double(p.mass[i])
                    if horizon != nil {
                        posSum += Double(simd_length(x - xt) / p.radius[i])
                        rotSum += rotationError(q, qt)
                    }
                    if jitterOn && flag & asleep != 0 {
                        jitter.bodyRows += 1
                        jitter.speed += Double(simd_length(u))
                        if b.info.y & asleep != 0 { jitter.asleep += 1 }
                    }
                    let speed = simd_length(u)
                    if !(speed <= top) && simd_length(ut3) <= top { boom = true }
                    // (Out of bounds where the solver's body isn't: a shot that misses rolls as far in both.)
                    func inside(_ x: SIMD3<Float>) -> Bool { x.x > -60 && x.x < 60 && x.z > -60 && x.z < 60 && x.y > -5 && x.y < 60 }
                    if !inside(x) && inside(xt) { boom = true }
                    if last {
                        centresR.append(x)
                        centresT.append(xt)
                        radiusSum += Double(p.radius[i])
                    }
                }
            }}}}}
            if boom && !accs[k].exploded {
                accs[k].exploded = true
                accs[k].firstRow = row
                print("exploded: seed \(p.spec.seed)\(p.spec.far ? " far" : "") at row \(row) (from row \(row0)); events at \(p.spec.events.map(\.step))")
            }
            // How closely the held body follows the grab (both runs have the same target: the spec's, `apply`'s).
            let g = track.world.grab
            if g.target.w > 0, Int(g.body) < B {
                let i = Int(g.body), b = track.world.bodies[i], s = p.episode.stateIndex(row, i), st = p.episode.state
                let anchor = SIMD3(g.anchor.x, g.anchor.y, g.anchor.z), target = SIMD3(g.target.x, g.target.y, g.target.z)
                let held = PhysicsMath.xyz(b.position) + PhysicsMath.qrot(b.rotation, anchor)
                let real = SIMD3(st[s], st[s + 1], st[s + 2]) + PhysicsMath.qrot(SIMD4(st[s + 3], st[s + 4], st[s + 5], st[s + 6]), anchor)
                let gr = p.episode.grab, r = row * Episode.grabWidth
                accs[k].grabGap += Double(simd_length(held - target))
                accs[k].realGrabGap += Double(simd_length(real - SIMD3(gr[r], gr[r + 1], gr[r + 2])))
                accs[k].grabRows += 1
            }
            if mass > 0 {
                let r = energyR / mass, t = energyT / mass
                accs[k].rolloutRise = max(accs[k].rolloutRise, r - accs[k].realStart)
                accs[k].excessMax = max(accs[k].excessMax, r - t)
                if last { accs[k].excessEnd = r - t; accs[k].realEnd = t }
            }
            if let h = horizon, enabled > 0 {
                accs[k].position[h] = posSum / Double(enabled)
                accs[k].rotation[h] = rotSum / Double(enabled)
            }
            // The deepest overlap of the step just taken (row - 1's), the rollout's contacts against the dataset's.
            do {
                let c = track.window.contacts
                var deepest: Float = 0
                for pair in Int(c.pairStarts[2])..<Int(c.pairStarts[3]) {
                    deepest = max(deepest, -c.pairData[pair * StepContacts.pairWidth])
                }
                accs[k].penSum += Double(deepest)
                accs[k].penMax = max(accs[k].penMax, Double(deepest))
                accs[k].penSteps += 1
                if let real = p.contacts {
                    var d: Float = 0
                    for pair in Int(real.pairStarts[row - 1])..<Int(real.pairStarts[row]) {
                        d = max(d, -real.pairData[pair * StepContacts.pairWidth])
                    }
                    accs[k].realPenSum += Double(d)
                    accs[k].realPenMax = max(accs[k].realPenMax, Double(d))
                }
            }
            if last && !centresR.isEmpty {
                // Symmetric mean nearest-neighbour distance between the two sets of centres.
                func oneWay(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>]) -> Double {
                    var sum = 0.0
                    for x in a {
                        var best = Float.infinity
                        for y in b { best = min(best, simd_distance_squared(x, y)) }
                        sum += Double(best.squareRoot())
                    }
                    return sum / Double(a.count)
                }
                let meanRadius = radiusSum / Double(centresR.count)
                accs[k].chamfer = 0.5 * (oneWay(centresR, centresT) + oneWay(centresT, centresR)) / meanRadius
            }
        }
    }
    return accs
}

/// The chaos floor: the real solver from row `row0`, every enabled body nudged 0.1 mm (a seeded direction), against the
/// episode's rows, at the horizons.
private func chaosRun(_ p: Prep, row0: Int, steps: Int, horizons: [Int]) -> (position: [Double], rotation: [Double]) {
    let world = p.world, B = p.episode.bodyCount
    StepContacts.load(p.episode, row: row0, into: world)
    var state = p.spec.seed &* 0x9E3779B97F4A7C15 &+ UInt64(row0) &+ 1
    func next() -> Float {   // SplitMix64, to [-1, 1]
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z ^= z >> 31
        return Float(z >> 40) / Float(1 << 23) - 1
    }
    for i in 0..<B {
        var direction = SIMD3(next(), next(), next())
        while simd_length_squared(direction) < 1e-4 { direction = SIMD3(next(), next(), next()) }
        direction = simd_normalize(direction)
        world.bodies[i].prevPosition = SIMD4(PhysicsMath.xyz(world.bodies[i].position), 0)
        world.bodies[i].prevRotation = world.bodies[i].rotation
        if p.episode.flags[row0 * B + i] & PhysicsWorld.disabledBit == 0 {
            world.bodies[i].position += SIMD4(direction * 1e-4, 0)
        }
    }
    world.broadEpoch = -1
    world.narrowEpoch = -1
    world.stepIndex = row0
    var position = [Double](repeating: .nan, count: horizons.count), rotation = position
    for n in 1...steps {
        world.step()
        PileScene.apply(p.spec, step: row0 + n, to: world)
        guard let h = horizons.firstIndex(of: n) else { continue }
        let row = row0 + n
        var posSum = 0.0, rotSum = 0.0, enabled = 0
        for i in 0..<B where p.episode.flags[row * B + i] & PhysicsWorld.disabledBit == 0 {
            let b = world.bodies[i], s = p.episode.stateIndex(row, i), st = p.episode.state
            let xt = SIMD3(st[s], st[s + 1], st[s + 2]), qt = SIMD4(st[s + 3], st[s + 4], st[s + 5], st[s + 6])
            posSum += Double(simd_length(PhysicsMath.xyz(b.position) - xt) / p.radius[i])
            rotSum += rotationError(b.rotation, qt)
            enabled += 1
        }
        if enabled > 0 { position[h] = posSum / Double(enabled); rotation[h] = rotSum / Double(enabled) }
    }
    return (position, rotation)
}

/// A rollout kind's report over the episodes' numbers.
private func summarise(_ accs: [Acc], startRow: Int, steps: Int, horizons: [Int], jitter: JitterSums?, hasContacts: Bool,
                       chaos: [(position: [Double], rotation: [Double])] = []) -> RolloutReport {
    var r = RolloutReport()
    r.startRow = startRow
    r.steps = steps
    r.horizons = horizons
    r.position = horizons.indices.map { h in Stat(accs.map { $0.position[h] }) }
    r.rotation = horizons.indices.map { h in Stat(accs.map { $0.rotation[h] }) }
    if !chaos.isEmpty {
        r.chaosPosition = horizons.indices.map { h in Stat(chaos.map { $0.position[h] }) }
        r.chaosRotation = horizons.indices.map { h in Stat(chaos.map { $0.rotation[h] }) }
    }
    r.energyEnd = Stat(accs.map(\.excessEnd))
    r.energyMax = Stat(accs.map { $0.excessMax.isFinite ? $0.excessMax : .nan })
    let dropping = accs.filter { $0.realStart - $0.realEnd > 0 }
    r.risingShare = dropping.isEmpty ? 0 : Double(dropping.filter { $0.rolloutRise > 0.05 * ($0.realStart - $0.realEnd) }.count) / Double(dropping.count)
    let n = Double(max(accs.count, 1))
    r.penetration.rolloutMean = 1000 * accs.map { $0.penSum / Double(max($0.penSteps, 1)) }.reduce(0, +) / n
    r.penetration.rolloutMax = 1000 * (accs.map(\.penMax).max() ?? 0)
    if hasContacts {
        r.penetration.realMean = 1000 * accs.map { $0.realPenSum / Double(max($0.penSteps, 1)) }.reduce(0, +) / n
        r.penetration.realMax = 1000 * (accs.map(\.realPenMax).max() ?? 0)
    }
    if let j = jitter {
        r.jitter = JitterReport(bodyRows: j.bodyRows, meanSpeed: j.bodyRows > 0 ? 1000 * j.speed / Double(j.bodyRows) : 0,
                                asleepShare: j.bodyRows > 0 ? Double(j.asleep) / Double(j.bodyRows) : 0)
    }
    r.chamfer = Stat(accs.map(\.chamfer))
    let exploded = accs.filter(\.exploded).map(\.firstRow).sorted()
    r.explosionShare = Double(exploded.count) / n
    r.firstExplosionMedian = exploded.isEmpty ? nil : exploded[exploded.count / 2]
    r.firstExplosionEarliest = exploded.first
    return r
}

/// `Rollout.Timing`'s fields, summed over rollouts.
private struct TimingSum {
    var physics = 0.0, features = 0.0, network = 0.0, integrate = 0.0
    var steps = 0, graphs = 0

    mutating func add(_ b: Rollout.Timing) {
        physics += b.physics
        features += b.features
        network += b.network
        integrate += b.integrate
        steps += b.steps
        graphs += b.graphs
    }
}

private func cost(_ t: TimingSum) -> CostReport {
    var c = CostReport()
    guard t.steps > 0, t.graphs > 0 else { return c }
    c.calls = t.steps
    c.graphsPerCall = Double(t.graphs) / Double(t.steps)
    c.msPerCall = 1000 * t.network / Double(t.steps)
    let per = 1000 / Double(t.graphs)
    c.physics = t.physics * per
    c.features = t.features * per
    c.network = t.network * per
    c.integrate = t.integrate * per
    c.total = c.physics + c.features + c.network + c.integrate
    return c
}

/// `eval <run> [--step S] [--data <dataset>] [--root DIR] [--runs-root DIR] [--episodes N] [--batch G]`: the test and
/// far episodes rolled out with the run's network, from row 0 for 600 steps and from row 300 for 300; `report.md` and
/// `eval.json` go into the run's folder.
func evaluate(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let runName = options.positional.first else {
        print("usage: eval <run> [--step S] [--data <dataset>] [--root DIR] [--runs-root DIR] [--episodes N] [--batch G]")
        return 2
    }
    do {
        return try runEvaluation(runName, options)
    } catch {
        print("eval: \(error)")
        return 1
    }
}

private func runEvaluation(_ runName: String, _ options: Options) throws -> Int32 {
    Memory.cacheLimit = 1 << 30
    let folder = RunFolder(name: runName, runsRoot: options.values["runs-root"])
    guard let config = try? folder.readConfig() else {
        print("eval: no run \(runName) in \(folder.url.deletingLastPathComponent().path)")
        return 1
    }
    var surrogate = try LoadedSurrogate(run: folder, step: options.values["step"].flatMap { Int($0) })
    try surrogate.use(options)
    // (Another precision than float32: its own report files, eval-<precision>.json and report-<precision>.md.)
    let suffix = try precision(options).flatMap { $0 == .float32 ? nil : "-" + $0.rawValue } ?? ""
    let dataName = options.values["data"] ?? config.data
    let rootPath = options.values["root"] ?? config.root
    let root = rootPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? Dataset.defaultRoot(name: dataName)
    let dataset = try Dataset.open(root: root)
    let cap = options.values["episodes"].flatMap { Int($0) } ?? Int.max
    let G = max(options.values["batch"].flatMap { Int($0) } ?? 32, 1)
    func capped(_ s: [UInt64]) -> [UInt64] { Array(s.prefix(cap)) }
    let sets: [(name: String, far: Bool, seeds: [UInt64])] = [
        ("usual", false, capped(dataset.seeds(split: .test, far: false))),
        ("far", true, capped(dataset.seeds(split: nil, far: true)))
    ].filter { !$0.2.isEmpty }
    guard !sets.isEmpty else {
        print("eval: no test episodes in \(root.path)")
        return 1
    }
    print("eval \(runName) step \(surrogate.step) (\(surrogate.kind.rawValue)) on \(dataName): "
          + sets.map { "\($0.name) \($0.seeds.count)" }.joined(separator: ", ") + " episodes, batches of \(G)")

    var report = EvalReport()
    report.run = runName
    report.step = surrogate.step
    report.kind = surrogate.kind.rawValue + (surrogate.contacts == .narrow ? "" : ", \(surrogate.contacts.rawValue) contacts")
    report.data = dataName
    report.batch = G
    report.date = ISO8601DateFormatter().string(from: Date())
    let started = Date()

    let kinds: [(name: String, row0: Int, steps: Int, horizons: [Int])] = [
        ("from row 0", 0, 600, [1, 10, 60, 300, 600]),
        ("from row 300", 300, 300, [1, 10, 60, 300])
    ]
    for set in sets {
        var accs: [[Acc]] = [[], []]
        var chaos: [[(position: [Double], rotation: [Double])]] = [[], []]
        var jitter = JitterSums()
        var timing = TimingSum()
        var bodies = 0, hasContacts = true, episodes = 0
        var hasGrab: [Bool] = [], hasEvents: [Bool] = []   // (per episode, in the accs' order)
        var batchStart = 0
        while batchStart < set.seeds.count {
            let seeds = set.seeds[batchStart..<min(batchStart + G, set.seeds.count)]
            batchStart += G
            let t0 = Date()
            let preps = try seeds.map { try Prep(dataset: dataset, seed: $0, far: set.far, contacts: surrogate.contacts) }
            guard preps.allSatisfy({ $0.episode.steps >= 600 }) else { throw TrainerFailure("an episode is shorter than 600 steps") }
            hasContacts = hasContacts && preps.allSatisfy { $0.contacts != nil }
            bodies += preps.reduce(0) { $0 + $1.episode.bodyCount }
            episodes += preps.count
            hasGrab += preps.map { $0.spec.grab != nil }
            hasEvents += preps.map { $0.spec.shotCount + $0.spec.blastCount > 0 }
            print(String(format: "%@ batch of %d built in %.1f s", set.name, preps.count, Date().timeIntervalSince(t0)))
            let rollout = Rollout(network: surrogate.network, normaliser: surrogate.normaliser, contacts: surrogate.contacts)
            for (index, kind) in kinds.enumerated() {
                let t1 = Date()
                accs[index] += runRollout(preps, rollout, row0: kind.row0, steps: kind.steps, horizons: kind.horizons,
                                          jitter: &jitter, jitterOn: index == 0)
                let took = Date().timeIntervalSince(t1)
                print(String(format: "%@ %@: %d tracks, %d steps in %.1f s (%.1f ms per step), elapsed %.0f s", set.name, kind.name, preps.count, kind.steps,
                             took, 1000 * took / Double(kind.steps), Date().timeIntervalSince(started)))
            }
            timing.add(rollout.timing)
            for p in preps.prefix(max(min(16, set.seeds.count) - chaos[0].count, 0)) {
                for (index, kind) in kinds.enumerated() {
                    chaos[index].append(chaosRun(p, row0: kind.row0, steps: kind.steps, horizons: kind.horizons))
                }
            }
            print(String(format: "%@ chaos floor: %d episodes, elapsed %.0f s", set.name, chaos[0].count, Date().timeIntervalSince(started)))
        }
        var s = SetReport()
        s.episodes = episodes
        s.meanBodies = Double(bodies) / Double(max(episodes, 1))
        s.fromStart = summarise(accs[0], startRow: 0, steps: 600, horizons: kinds[0].horizons, jitter: jitter, hasContacts: hasContacts, chaos: chaos[0])
        s.fromMiddle = summarise(accs[1], startRow: 300, steps: 300, horizons: kinds[1].horizons, jitter: nil, hasContacts: hasContacts, chaos: chaos[1])
        s.batched = cost(timing)
        // The same summaries over the episodes with a grab, with shots or blasts, and with neither (one with both is in
        // both of the first two). No chaos floor and no jitter per group.
        let membership: [(name: String, picks: [Int])] = [
            ("grab", hasGrab.indices.filter { hasGrab[$0] }),
            ("shots or blasts", hasEvents.indices.filter { hasEvents[$0] }),
            ("neither", hasGrab.indices.filter { !hasGrab[$0] && !hasEvents[$0] })
        ]
        var groups: [GroupReport] = []
        for m in membership where !m.picks.isEmpty {
            var g = GroupReport()
            g.name = m.name
            g.episodes = m.picks.count
            g.fromStart = summarise(m.picks.map { accs[0][$0] }, startRow: 0, steps: 600, horizons: kinds[0].horizons, jitter: nil, hasContacts: hasContacts)
            g.fromMiddle = summarise(m.picks.map { accs[1][$0] }, startRow: 300, steps: 300, horizons: kinds[1].horizons, jitter: nil, hasContacts: hasContacts)
            let rows = m.picks.reduce(0) { $0 + accs[0][$1].grabRows }
            if rows > 0 {
                g.grabGap = m.picks.reduce(0.0) { $0 + accs[0][$1].grabGap } / Double(rows)
                g.realGrabGap = m.picks.reduce(0.0) { $0 + accs[0][$1].realGrabGap } / Double(rows)
            }
            groups.append(g)
        }
        print("\(set.name) groups: " + membership.map { "\($0.name) \($0.picks.count)" }.joined(separator: ", ") + " episodes")
        // (a set with no grab, shots or blasts is one group, "neither": no table)
        if groups.contains(where: { $0.name != "neither" }) { s.groups = groups }
        report.sets[set.name] = s
    }

    // The cost of one track alone, and of the solver on the same kind of piles.
    let usual = sets.first { !$0.far } ?? sets[0]
    let costSteps = 120
    do {
        let p = try Prep(dataset: dataset, seed: usual.seeds[0], far: usual.far, contacts: surrogate.contacts)
        let rollout = Rollout(network: surrogate.network, normaliser: surrogate.normaliser, contacts: surrogate.contacts)
        rollout.add(spec: p.spec, world: p.world, constants: p.constants, episode: p.episode, motion: p.motion, row: 0)
        for _ in 0..<costSteps { rollout.step([0]) }
        var one = TimingSum()
        one.add(rollout.timing)
        report.single = cost(one)
        print(String(format: "one track alone: %.2f ms per step (physics %.2f, features %.2f, network %.2f)", report.single.total,
                     report.single.physics, report.single.features, report.single.network))
    }
    do {
        let seeds = usual.seeds.prefix(8)
        var seconds = 0.0, bodies = 0
        for seed in seeds {
            let spec = PileScene.spec(seed: seed, far: usual.far)
            let world = PileScene.world(spec)
            bodies += world.bodies.count
            let t0 = Date()
            for t in 0..<costSteps {
                PileScene.apply(spec, step: t, to: world)
                world.step()
            }
            seconds += Date().timeIntervalSince(t0)
        }
        report.solver = SolverCost(episodes: seeds.count, steps: costSteps, meanBodies: Double(bodies) / Double(seeds.count),
                                   msPerStep: 1000 * seconds / Double(seeds.count * costSteps))
        print(String(format: "solver: %.2f ms per step (%.1f bodies on average)", report.solver.msPerStep, report.solver.meanBodies))
    }

    // Determinism, in three parts: the network alone, the physics alone (stepped by the true motion), the whole rollout.
    do {
        let seeds = Array(usual.seeds.prefix(4))
        func fresh(row: Int) throws -> (Rollout, [Prep]) {
            let preps = try seeds.map { try Prep(dataset: dataset, seed: $0, far: usual.far, contacts: surrogate.contacts) }
            let rollout = Rollout(network: surrogate.network, normaliser: surrogate.normaliser, contacts: surrogate.contacts)
            for p in preps { rollout.add(spec: p.spec, world: p.world, constants: p.constants, episode: p.episode, motion: p.motion, row: row) }
            return (rollout, preps)
        }
        func networkCheck() throws -> NetworkCheck {
            let (rollout, preps) = try fresh(row: 300)
            let which = Array(preps.indices)
            rollout.begin(which)
            let batch = rollout.graphs(which)
            let outputs = (0..<3).map { _ in rollout.predict(batch) }
            var c = NetworkCheck()
            c.calls = 3
            c.outputs = outputs[0].count
            for o in outputs.dropFirst() {
                for i in o.indices where o[i].bitPattern != outputs[0][i].bitPattern {
                    c.identical = false
                    c.maxDifference = max(c.maxDifference, Double(abs(o[i] - outputs[0][i])))
                }
            }
            return c
        }
        func poses(physicsOnly: Bool, steps: Int) throws -> [Float] {
            let (rollout, preps) = try fresh(row: 0)
            let which = Array(preps.indices)
            var out: [Float] = []
            for _ in 0..<steps {
                if physicsOnly {
                    rollout.begin(which)
                    let batch = rollout.graphs(which)
                    var all: [Float] = []
                    for k in which { all += rollout.asOutput(k, rollout.correctiveTargets(k, toward: preps[k].episode).targets) }
                    rollout.finish(which, batch, all)
                } else {
                    rollout.step(which)
                }
                for p in preps {
                    for b in p.world.bodies {
                        out += [b.position.x, b.position.y, b.position.z, b.rotation.x, b.rotation.y, b.rotation.z, b.rotation.w]
                    }
                }
            }
            return out
        }
        func poseCheck(physicsOnly: Bool) throws -> PoseCheck {
            let steps = 60
            let a = try poses(physicsOnly: physicsOnly, steps: steps), b = try poses(physicsOnly: physicsOnly, steps: steps)
            var d = PoseCheck()
            d.tracks = seeds.count
            d.steps = steps
            if a.count != b.count { d.identical = false }
            for i in a.indices where a[i].bitPattern != b[i].bitPattern {
                d.identical = false
                let diff = Double(abs(a[i] - b[i]))
                if i % 7 < 3 { d.maxPositionDifference = max(d.maxPositionDifference, diff) } else { d.maxRotationDifference = max(d.maxRotationDifference, diff) }
            }
            return d
        }
        var d = DeterminismReport()
        d.network = try networkCheck()
        d.networkCPU = try Device.withDefaultDevice(.cpu) { try networkCheck() }
        d.physics = try poseCheck(physicsOnly: true)
        d.whole = try poseCheck(physicsOnly: false)
        report.determinism = d
        print("determinism: network \(d.network.identical ? "identical" : "differs by \(d.network.maxDifference)")"
              + ", network on the CPU \(d.networkCPU!.identical ? "identical" : "differs by \(d.networkCPU!.maxDifference)")"
              + ", physics \(d.physics.identical ? "identical" : "differs (position \(d.physics.maxPositionDifference))")"
              + ", whole \(d.whole.identical ? "identical" : "differs (position \(d.whole.maxPositionDifference))")")
    }

    // The rest test (RestTest.swift) on the usual test episodes, with the solver's as the reference.
    if let usual = sets.first(where: { !$0.far }) {
        let entries = try usual.seeds.map {
            RestEntry(spec: PileScene.spec(seed: $0, far: false), episode: try dataset.read(seed: $0), constants: try dataset.constants(seed: $0, far: false))
        }
        report.rest = restTest(entries, surrogate: surrogate.surrogate)
        report.restSolver = restTest(entries, surrogate: nil)
        print("network " + report.rest!.line)
        print("solver  " + report.restSolver!.line)
    }

    try report.json().write(to: folder.url.appendingPathComponent("eval\(suffix).json"), options: .atomic)
    try report.markdown().write(to: folder.url.appendingPathComponent("report\(suffix).md"), atomically: true, encoding: .utf8)

    print(String(format: "\nevaluated in %.0f s: %@", Date().timeIntervalSince(started), folder.url.path))
    for set in sets {
        let s = report.sets[set.name]!
        func line(_ name: String, _ r: RolloutReport) {
            let h = r.horizons.indices.map { "\(r.horizons[$0]): \(String(format: "%.3f", r.position[$0].mean))r/\(String(format: "%.2f", r.rotation[$0].mean))deg" }
            print("  \(set.name) \(name): position / rotation error by horizon  " + h.joined(separator: "  ")
                  + String(format: "; explosions %.0f %%; penetration max %.1f mm", 100 * r.explosionShare, r.penetration.rolloutMax))
        }
        line("a", s.fromStart)
        line("b", s.fromMiddle)
    }
    return 0
}
