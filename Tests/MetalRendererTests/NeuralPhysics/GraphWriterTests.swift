import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// GraphWriter.swift: the fast writer's batches are the reference's (FrameInput, FeatureBuilder.graph, addNoise,
/// GraphBatch.concat, Normaliser.tensors), unscaled and scaled, with noise, over steps with grabs, shots and blasts.
final class GraphWriterTests: XCTestCase {
    private func loaded() -> (LoadedEpisode, Episode, StepContacts, [BodyConstants]) {
        var s = PileScene.spec(seed: 0, far: false)
        for seed in UInt64(0)..<500 {
            let c = PileScene.spec(seed: seed, far: false)
            if c.bodies.count <= 30 { s = c; break }
        }
        s.grab = PileGrabTrack(body: 0, anchor: [0.01, 0, 0], start: 30, end: 90, points: [.zero, [0.5, 0.6, 0], [1, 0.4, 0.3]])
        s.events = [.shot(step: 50, body: s.bodies.count, origin: [3, 1, 0], direction: normalize(SIMD3(-1, -0.1, 0)), speed: 12),
                    .blast(step: 120, origin: [0, 0.3, 0], radius: 1.5, push: 4)]
        let e = PileScene.record(s, steps: 160)
        let c = StepContacts.find(s, e), k = BodyConstants.of(s, PileScene.world(s))
        return (LoadedEpisode(episode: e, contacts: c, constants: k), e, c, k)
    }

    /// The reference's batch of these items.
    private func reference(_ e: Episode, _ c: StepContacts, _ k: [BodyConstants], _ items: [GraphWriter.Item],
                           noise: FeatureBuilder.Noise?) -> GraphBatch {
        GraphBatch.concat(items.map { item in
            var f = FrameInput.episode(e, c, step: item.step)
            var t = FrameInput.targets(e, step: item.step, history: f.history)
            if let noise {
                var r = SplitMix64(seed: item.noiseSeed)
                FeatureBuilder.addNoise(noise, to: &f, targets: &t, rng: &r)
            }
            return FeatureBuilder.graph(k, f, targets: t)
        })
    }

    private func close(_ a: [Float], _ b: [Float], _ what: String, accuracy: Float = 1e-5, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, what, file: file, line: line)
        var worst: Float = 0
        for (x, y) in zip(a, b) { worst = max(worst, abs(x - y) / max(1, abs(y))) }
        XCTAssertLessThan(worst, accuracy, what, file: file, line: line)
    }

    private let items = [0, 1, 2, 29, 31, 49, 50, 51, 52, 88, 90, 119, 120, 121, 159].enumerated().map {
        GraphWriter.Item(episode: 0, step: $0.element, noiseSeed: UInt64(100 + $0.offset))
    }

    func testUnscaledBatchesAreTheReferences() {
        let (l, e, c, k) = loaded()
        for noise in [nil, FeatureBuilder.Noise(linear: 0.01, angular: 0.1)] {
            let fast = GraphWriter.batch([l], items, noise: noise, scale: nil), slow = reference(e, c, k, items, noise: noise)
            XCTAssertEqual(fast.nodeCount, slow.nodeCount)
            XCTAssertEqual(fast.edgeCount, slow.edgeCount)
            XCTAssertGreaterThan(fast.edgeCount, 100)
            XCTAssertEqual(fast.nodeStarts, slow.nodeStarts)
            XCTAssertEqual(fast.senders, slow.senders)
            XCTAssertEqual(fast.receivers, slow.receivers)
            XCTAssertEqual(fast.neighbours, slow.neighbours)
            XCTAssertEqual(fast.moving, slow.moving)
            XCTAssertEqual(fast.radii, slow.radii)
            close(fast.nodes, slow.nodes, "nodes")
            close(fast.edges, slow.edges, "edges")
            close(fast.targets, slow.targets, "targets", accuracy: 1e-4)
        }
    }

    func testScaledBatchesAreTheReferencesTensors() {
        let (l, e, c, k) = loaded()
        let noise = FeatureBuilder.Noise(linear: 0.01, angular: 0.1)
        let n = Normaliser.fit([reference(e, c, k, items, noise: nil)])
        let fast = n.tensors(GraphWriter.batch([l], items, noise: noise, scale: GraphWriter.Scale(n)))
        let slow = n.tensors(reference(e, c, k, items, noise: noise))
        XCTAssertEqual(fast.edges.shape, slow.edges.shape)
        close(fast.nodes.asArray(Float.self), slow.nodes.asArray(Float.self), "nodes", accuracy: 1e-4)
        close(fast.edges.asArray(Float.self), slow.edges.asArray(Float.self), "edges", accuracy: 1e-4)
        close(fast.targets.asArray(Float.self), slow.targets.asArray(Float.self), "targets", accuracy: 1e-3)
        XCTAssertEqual(fast.neighbours.asArray(Int32.self), slow.neighbours.asArray(Int32.self))
        XCTAssertEqual(fast.neighbourMask.asArray(Float.self), slow.neighbourMask.asArray(Float.self))
    }

    /// The episode's motion is FrameInput's history and targets, row by row.
    func testMotionIsTheFramesHistoryAndTargets() {
        let (l, e, c, _) = loaded()
        for t in [0, 1, 50, 51, 120, 121, 158] {
            let f = FrameInput.episode(e, c, step: t), targets = FrameInput.targets(e, step: t, history: f.history)
            for i in 0..<e.bodyCount {
                for j in 0..<6 {
                    XCTAssertEqual(l.motion.u[(t * e.bodyCount + i) * 6 + j], f.history[i * FrameInput.historyWidth + j], accuracy: 1e-5)
                    XCTAssertEqual(l.motion.targets[(t * e.bodyCount + i) * 6 + j], targets[i * 6 + j], accuracy: 1e-4)
                }
            }
        }
    }
}
