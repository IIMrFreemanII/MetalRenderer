import XCTest
import simd
import MLX
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// Rollout.swift: a rollout's first graph is the training writer's for the same row, and stepping the worlds by the
/// true motion (`correctiveTargets`) replays the recorded episode, through a grab, a shot and a blast, and asleep.
final class RolloutTests: XCTestCase {
    /// A network the tests never call.
    private final class Unused: SurrogateNetwork {
        func callAsFunction(_ g: GraphTensors) -> MLXArray { fatalError("not called") }
    }

    private func recorded(steps: Int) -> (PileSpec, Episode) {
        var s = PileScene.spec(seed: 0, far: false)
        for seed in UInt64(0)..<500 {
            let c = PileScene.spec(seed: seed, far: false)
            if c.bodies.count <= 30 { s = c; break }
        }
        s.grab = PileGrabTrack(body: 0, anchor: [0.01, 0, 0], start: 30, end: 90, points: [.zero, [0.5, 0.6, 0], [1, 0.4, 0.3]])
        s.events = [.shot(step: 50, body: s.bodies.count, origin: [3, 1, 0], direction: normalize(SIMD3(-1, -0.1, 0)), speed: 12),
                    .blast(step: 120, origin: [0, 0.3, 0], radius: 1.5, push: 4)]
        return (s, PileScene.record(s, steps: steps))
    }

    func testTheFirstGraphIsTheWritersForItsRow() {
        let (s, e) = recorded(steps: 60)
        let contacts = StepContacts.find(s, e), world = PileScene.world(s), constants = BodyConstants.of(s, world)
        let loaded = LoadedEpisode(episode: e, contacts: contacts, constants: constants)
        for row in [0, 1, 40] {
            let rollout = Rollout(network: Unused(), normaliser: .identity)
            let k = rollout.add(spec: s, world: PileScene.world(s), constants: constants, episode: e, motion: loaded.motion, row: row)
            rollout.begin([k])
            rollout.setTargets(k, Array(loaded.motion.targets[(row * e.bodyCount * 6)..<((row + 1) * e.bodyCount * 6)]))
            let mine = rollout.graphs([k])
            let theirs = GraphWriter.batch([loaded], [GraphWriter.Item(episode: 0, step: row, noiseSeed: 0)], noise: nil,
                                           scale: GraphWriter.Scale(.identity))
            XCTAssertEqual(mine.nodeCount, theirs.nodeCount)
            XCTAssertEqual(mine.edgeCount, theirs.edgeCount, "row \(row)")
            if row == 40 { XCTAssertGreaterThan(mine.edgeCount, 10) }
            XCTAssertEqual(mine.senders, theirs.senders)
            XCTAssertEqual(mine.receivers, theirs.receivers)
            XCTAssertEqual(mine.neighbours, theirs.neighbours)
            XCTAssertEqual(mine.moving, theirs.moving)
            XCTAssertEqual(mine.nodes.map(\.bitPattern), theirs.nodes.map(\.bitPattern), "row \(row)")
            XCTAssertEqual(mine.edges.map(\.bitPattern), theirs.edges.map(\.bitPattern), "row \(row)")
            XCTAssertEqual(mine.targets.map(\.bitPattern), theirs.targets.map(\.bitPattern), "row \(row)")
        }
    }

    /// `add(wake:)` (the fine-tuning's rest items): the row's sleepers awake where they lie, still; the rest as recorded.
    func testWakeWakesTheSleepersWhereTheyLie() {
        let (s, e) = recorded(steps: 200)
        let B = e.bodyCount, row = 199
        let sleepers = (0..<B).filter { e.flags[row * B + $0] & PhysicsWorld.asleep != 0 }
        XCTAssertFalse(sleepers.isEmpty, "the pile sleeps by its last row")
        let world = PileScene.world(s), constants = BodyConstants.of(s, world)
        let rollout = Rollout(network: Unused(), normaliser: .identity)
        rollout.add(spec: s, world: world, constants: constants, episode: e, motion: EpisodeMotion(e), row: row, wake: true)
        for i in 0..<B {
            let b = world.bodies[i], x = e.stateIndex(row, i)
            XCTAssertEqual(b.info.y & PhysicsWorld.asleep, 0, "body \(i)")
            XCTAssertEqual(PhysicsMath.xyz(b.position), SIMD3(e.state[x], e.state[x + 1], e.state[x + 2]), "body \(i)")
            XCTAssertEqual(b.info.y & ~PhysicsWorld.asleep, e.flags[row * B + i] & ~PhysicsWorld.asleep, "body \(i)")
            if sleepers.contains(i) {
                XCTAssertEqual(PhysicsMath.xyz(b.velocity), .zero, "body \(i)")
                XCTAssertEqual(PhysicsMath.xyz(b.angular), .zero, "body \(i)")
            }
        }
    }

    /// A step with no body moving (all asleep) calls no network (`Unused` would stop the test), and every output is 0.
    func testASettledStepCallsNoNetwork() {
        let (s, e) = recorded(steps: 200)
        let world = PileScene.world(s), constants = BodyConstants.of(s, world)
        let rollout = Rollout(network: Unused(), normaliser: .identity)
        let k = rollout.add(spec: s, world: world, constants: constants, episode: e, motion: EpisodeMotion(e), row: 199)
        rollout.begin([k])
        var batch = rollout.graphs([k])
        batch.moving = [Float](repeating: 0, count: batch.nodeCount)
        let out = Rollout.predict(Unused(), .identity, batch)
        XCTAssertEqual(out.count, batch.nodeCount * FeatureLayout.target)
        XCTAssertFalse(out.contains { $0 != 0 })
    }

    func testTheTrueMotionReplaysTheEpisode() {
        let steps = 200
        let (s, e) = recorded(steps: steps)
        let world = PileScene.world(s), constants = BodyConstants.of(s, world)
        let rollout = Rollout(network: Unused(), normaliser: .identity)
        let k = rollout.add(spec: s, world: world, constants: constants, episode: e, motion: EpisodeMotion(e), row: 0)
        rollout.tracks[k].pullsGrab = false   // (the recorded steps already hold it)
        let B = e.bodyCount
        var worst: Float = 0, worstTurn: Float = 0, flagsDiffer = 0, asleep = 0
        for t in 0..<steps {
            rollout.begin([k])
            let batch = rollout.graphs([k])
            let (targets, drift) = rollout.correctiveTargets(k, toward: e)
            XCTAssertLessThan(drift.max() ?? 0, 1e-3, "row \(t)")
            rollout.finish([k], batch, rollout.asOutput(k, targets))
            XCTAssertEqual(rollout.tracks[k].row, t + 1)
            for i in 0..<B {
                let b = world.bodies[i], r = e.stateIndex(t + 1, i)
                worst = max(worst, length(PhysicsMath.xyz(b.position) - SIMD3(e.state[r], e.state[r + 1], e.state[r + 2])))
                let q = SIMD4(e.state[r + 3], e.state[r + 4], e.state[r + 5], e.state[r + 6])
                worstTurn = max(worstTurn, 1 - abs(dot(b.rotation, q)))
                // (Flags compared as the next step's start finds them would need its waking; here only who sleeps.)
                if (b.info.y & PhysicsWorld.asleep) != (e.flags[(t + 1) * B + i] & PhysicsWorld.asleep) { flagsDiffer += 1 }
                if b.info.y & PhysicsWorld.asleep != 0 { asleep += 1 }
            }
        }
        XCTAssertLessThan(worst, 1e-3, "position (m)")
        XCTAssertLessThan(worstTurn, 1e-6, "rotation (1 - |q.q'|)")
        XCTAssertLessThan(Float(flagsDiffer), 0.01 * Float(steps * B), "sleep differs")
        XCTAssertGreaterThan(asleep, 0, "someone sleeps")
        XCTAssertEqual(rollout.tracks[k].failures, 0)
    }
}
