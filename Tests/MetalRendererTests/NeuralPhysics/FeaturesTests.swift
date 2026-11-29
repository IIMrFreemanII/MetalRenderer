import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// Features.swift and Normaliser.swift: step velocities and `integrate` invert each other, a step's targets take each
/// body to the episode's next row (kicks and all), the graph doesn't care where the pile is, and the edges, lists,
/// noise and scaling are as the layout says.
final class FeaturesTests: XCTestCase {
    private let dt = PhysicsWorld.stepLength

    /// A small pile with a grab, a shot and a blast, recorded, with its contacts.
    private func sample(steps: Int = 200) -> (PileSpec, Episode, StepContacts, [BodyConstants]) {
        var s = PileScene.spec(seed: 0, far: false)
        for seed in UInt64(0)..<500 {
            let c = PileScene.spec(seed: seed, far: false)
            if c.bodies.count <= 30 { s = c; break }
        }
        s.grab = PileGrabTrack(body: 0, anchor: [0.01, 0, 0], start: 30, end: 90, points: [.zero, [0.5, 0.6, 0], [1, 0.4, 0.3]])
        s.events = [.shot(step: 50, body: s.bodies.count, origin: [3, 1, 0], direction: normalize(SIMD3(-1, -0.1, 0)), speed: 12),
                    .blast(step: 120, origin: [0, 0.3, 0], radius: 1.5, push: 4)]
        let e = PileScene.record(s, steps: steps)
        return (s, e, StepContacts.find(s, e), BodyConstants.of(s, PileScene.world(s)))
    }

    func testStepVelocitiesAndIntegrateInvertEachOther() {
        var rng = SplitMix64(seed: 3)
        for _ in 0..<200 {
            let q = PhysicsMath.qnormalize(SIMD4(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1)))
            let v = SIMD3(rng.range(-5, 5), rng.range(-5, 5), rng.range(-5, 5)), w = SIMD3(rng.range(-20, 20), rng.range(-20, 20), rng.range(-20, 20))
            let x = SIMD3(rng.range(-3, 3), rng.range(0, 3), rng.range(-3, 3))
            let (x1, q1) = integrate(x, q, v, w, dt)
            XCTAssertLessThan(length(stepVelocity(x, x1, dt) - v), 1e-3)
            XCTAssertLessThan(length(stepAngular(q, q1, dt) - w), 2e-2, "w \(w)")
        }
    }

    /// u(t) plus the target, integrated from row t, is row t + 1: the network's job is exactly the step.
    func testTargetsTakeEachBodyToTheNextRow() {
        let (_, e, contacts, _) = sample()
        XCTAssertFalse(e.kicks.isEmpty, "the shot and the blast should have kicked")
        var worst: Float = 0, worstTurn: Float = 0
        for t in 0..<e.steps {
            let f = FrameInput.episode(e, contacts, step: t)
            let targets = FrameInput.targets(e, step: t, history: f.history)
            for i in 0..<e.bodyCount where f.flags[i] & PhysicsWorld.disabledBit == 0 {
                let h = i * FrameInput.historyWidth
                let v = SIMD3(f.history[h], f.history[h + 1], f.history[h + 2]) + SIMD3(targets[i * 6], targets[i * 6 + 1], targets[i * 6 + 2])
                let w = SIMD3(f.history[h + 3], f.history[h + 4], f.history[h + 5])
                    + SIMD3(targets[i * 6 + 3], targets[i * 6 + 4], targets[i * 6 + 5])
                let (x1, q1) = integrate(f.positions[i], f.rotations[i], v, w, dt)
                let s = e.stateIndex(t + 1, i)
                worst = max(worst, length(x1 - SIMD3(e.state[s], e.state[s + 1], e.state[s + 2])))
                let q = SIMD4(e.state[s + 3], e.state[s + 4], e.state[s + 5], e.state[s + 6])
                worstTurn = max(worstTurn, 1 - abs(dot(q1, q)))
            }
        }
        XCTAssertLessThan(worst, 2e-5, "m")
        XCTAssertLessThan(worstTurn, 1e-6)
    }

    /// The shot's ball starts its flight with the shot's velocity, though its poses before were still.
    func testAShotsKickIsInItsVelocity() {
        let (s, e, contacts, _) = sample()
        guard case .shot(let step, let ball, _, let direction, let speed) = s.events[0] else { return XCTFail() }
        let f = FrameInput.episode(e, contacts, step: step)
        let h = ball * FrameInput.historyWidth
        XCTAssertLessThan(length(SIMD3(f.history[h], f.history[h + 1], f.history[h + 2]) - direction * speed), 1e-4)
        let before = FrameInput.episode(e, contacts, step: step - 1)
        XCTAssertNotEqual(before.flags[ball] & PhysicsWorld.disabledBit, 0)
    }

    func testTheGraphDoesntCareWhereThePileIs() {
        let (_, e, contacts, constants) = sample()
        let f = FrameInput.episode(e, contacts, step: 150)
        var moved = f
        let shift = SIMD3<Float>(5, 0, -3)
        moved.positions = f.positions.map { $0 + shift }
        moved.target = f.target + shift
        var data = Array(f.pairData)
        for p in 0..<(data.count / StepContacts.pairWidth) {
            for k in [4, 7] { for c in 0..<3 { data[p * StepContacts.pairWidth + k + c] += shift[c] } }
        }
        moved.pairData = data[...]
        let a = FeatureBuilder.graph(constants, f), b = FeatureBuilder.graph(constants, moved)
        XCTAssertGreaterThan(a.edgeCount, 0)
        XCTAssertEqual(a.nodes, b.nodes)
        XCTAssertEqual(a.senders, b.senders)
        for (x, y) in zip(a.edges, b.edges) { XCTAssertEqual(x, y, accuracy: 1e-5) }
    }

    func testEdgesComeInPairsAndListsKeepTheirLimits() {
        let (_, e, contacts, constants) = sample()
        let f = FrameInput.episode(e, contacts, step: 150)
        let g = FeatureBuilder.graph(constants, f)
        let W = FeatureLayout.edge
        var k = 0
        while k < g.edgeCount {
            if g.edges[k * W + 18] == 1 {
                XCTAssertEqual(g.senders[k], g.receivers[k], "a static edge's sender is its receiver")
                XCTAssertEqual(Array(g.edges[(k * W)..<(k * W + 4)]), [0, 0, 0, 0])
                k += 1
            } else {
                XCTAssertEqual(g.senders[k], g.receivers[k + 1])
                XCTAssertEqual(g.receivers[k], g.senders[k + 1])
                for c in 5..<8 { XCTAssertEqual(g.edges[k * W + c], -g.edges[(k + 1) * W + c]) }   // (opposite normals)
                for c in 0..<3 { XCTAssertEqual(g.edges[k * W + c], -g.edges[(k + 1) * W + c], accuracy: 1e-6) }
                k += 2
            }
        }
        let K = FeatureLayout.neighbours
        for i in 0..<g.nodeCount {
            let list = Array(g.neighbours[(i * K)..<((i + 1) * K)])
            for (slot, edge) in list.enumerated() where edge >= 0 {
                XCTAssertEqual(g.receivers[Int(edge)], Int32(i))
                XCTAssertEqual(g.edges[Int(edge) * W + 18] == 1, slot >= FeatureLayout.neighbourBodies, "statics after bodies")
            }
        }
    }

    /// Noise moves the inputs and the targets the other way: what the step gets to stays put.
    func testNoiseLeavesTheStepsEnd() {
        let (_, e, contacts, _) = sample()
        let clean = FrameInput.episode(e, contacts, step: 150)
        let cleanTargets = FrameInput.targets(e, step: 150, history: clean.history)
        var noisy = clean, noisyTargets = cleanTargets, rng = SplitMix64(seed: 9)
        FeatureBuilder.addNoise(.init(linear: 0.05, angular: 0.2), to: &noisy, targets: &noisyTargets, rng: &rng)
        XCTAssertNotEqual(noisy.history, clean.history)
        for i in 0..<e.bodyCount {
            for c in 0..<6 {
                let h = i * FrameInput.historyWidth + c
                XCTAssertEqual(noisy.history[h] + noisyTargets[i * 6 + c], clean.history[h] + cleanTargets[i * 6 + c], accuracy: 1e-5)
            }
        }
    }

    func testTheNormaliserCentresAndScales() {
        let (_, e, contacts, constants) = sample()
        let graphs = stride(from: 0, to: e.steps, by: 10).map { t -> GraphBatch in
            let f = FrameInput.episode(e, contacts, step: t)
            return FeatureBuilder.graph(constants, f, targets: FrameInput.targets(e, step: t, history: f.history))
        }
        let n = Normaliser.fit(graphs)
        XCTAssertEqual(n.nodeMean.count, FeatureLayout.node)
        let batch = GraphBatch.concat(graphs)
        let t = n.tensors(batch)
        XCTAssertEqual(t.nodes.shape, [batch.nodeCount, FeatureLayout.node])
        XCTAssertEqual(t.edges.shape, [batch.edgeCount + 1, FeatureLayout.edge])
        let mean = t.nodes.mean(axis: 0).asArray(Float.self)
        for m in mean { XCTAssertEqual(m, 0, accuracy: 1e-3) }
        let data = try! JSONEncoder().encode(n)
        XCTAssertEqual(try JSONDecoder().decode(Normaliser.self, from: data), n)
    }
}
