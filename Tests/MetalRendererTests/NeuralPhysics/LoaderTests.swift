import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// ContactsFile.swift and Loader.swift, on a tiny dataset of short episodes made in a temp folder.
final class LoaderTests: XCTestCase {
    private var root: URL!
    private var dataset: Dataset!
    private var contacts: [UInt64: StepContacts] = [:]
    private var seeds: [UInt64] = []   // (two train, one val)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("loader-tests-\(UUID().uuidString)")
        dataset = try Dataset.create(root: root)
        var train: [UInt64] = [], val: UInt64?
        for seed in UInt64(0)..<2000 where train.count < 2 || val == nil {   // (small piles keep the test quick)
            guard PileScene.spec(seed: seed, far: false).bodies.count <= 40 else { continue }
            if seed % 10 == 8 { if val == nil { val = seed } } else if seed % 10 < 8 && train.count < 2 { train.append(seed) }
        }
        seeds = train + [try XCTUnwrap(val)]
        for seed in seeds {
            let spec = PileScene.spec(seed: seed, far: false)
            let episode = PileScene.record(spec, steps: 40)
            try dataset.write(episode, far: false, seconds: 0)
            let c = StepContacts.find(spec, episode)
            try dataset.writeContacts(c, seed: seed)
            contacts[seed] = c
            specs[seed] = spec
        }
    }

    private var specs: [UInt64: PileSpec] = [:]

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testContactsFileRoundTrips() throws {
        for seed in seeds {
            XCTAssertTrue(dataset.hasContacts(seed: seed))
            let back = try dataset.readContacts(seed: seed)
            XCTAssertTrue(back.sameBits(as: contacts[seed]!))
        }
        XCTAssertFalse(dataset.hasContacts(seed: 99))
    }

    func testTwoLoadersWithOneSeedGiveTheSameBatches() throws {
        let noise = FeatureBuilder.Noise(linear: 0.003, angular: 0.03)
        let a = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 4, noise: noise, seed: 5)
        let b = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 4, noise: noise, seed: 5)
        defer { a.stop(); b.stop() }
        for _ in 0..<3 {
            let x = try a.next(), y = try b.next()
            XCTAssertEqual(x.nodeStarts, y.nodeStarts)
            XCTAssertEqual(x.senders, y.senders)
            XCTAssertEqual(x.neighbours, y.neighbours)
            XCTAssertEqual(x.nodes.map(\.bitPattern), y.nodes.map(\.bitPattern))
            XCTAssertEqual(x.edges.map(\.bitPattern), y.edges.map(\.bitPattern))
            XCTAssertEqual(x.targets.map(\.bitPattern), y.targets.map(\.bitPattern))
        }
        let c = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 4, noise: noise, seed: 6)
        defer { c.stop() }
        XCTAssertNotEqual(try c.next().nodes.map(\.bitPattern), try BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 4, noise: noise, seed: 5).next().nodes.map(\.bitPattern))
    }

    func testABatchsStartsAndCountsAddUp() throws {
        let loader = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 5, seed: 2)
        defer { loader.stop() }
        let g = try loader.next()
        XCTAssertEqual(g.nodeStarts.count, 6)
        XCTAssertEqual(Int(g.nodeStarts.last!), g.nodeCount)
        XCTAssertEqual(g.nodes.count, g.nodeCount * FeatureLayout.node)
        XCTAssertEqual(g.edges.count, g.edgeCount * FeatureLayout.edge)
        XCTAssertEqual(g.senders.count, g.edgeCount)
        XCTAssertEqual(g.moving.count, g.nodeCount)
        XCTAssertEqual(g.targets.count, g.nodeCount * FeatureLayout.target)
        XCTAssertEqual(g.neighbours.count, g.nodeCount * FeatureLayout.neighbours)
        for k in 1..<g.nodeStarts.count { XCTAssertGreaterThan(g.nodeStarts[k], g.nodeStarts[k - 1]) }
        for e in 0..<g.edgeCount {
            XCTAssertTrue(g.senders[e] >= 0 && Int(g.senders[e]) < g.nodeCount && g.receivers[e] >= 0 && Int(g.receivers[e]) < g.nodeCount)
            // (an edge stays inside its graph)
            let graph = g.nodeStarts.lastIndex { $0 <= g.receivers[e] }!
            XCTAssertTrue(g.nodeStarts[graph] <= g.senders[e] && g.senders[e] < g.nodeStarts[graph + 1])
        }
    }

    /// Without noise the targets are the episode's, whichever step was sampled.
    func testNoNoiseTargetsAreTheFrameInputs() throws {
        let loader = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 1, seed: 3)
        defer { loader.stop() }
        let g = try loader.next()
        var found = false
        for seed in seeds.prefix(2) {
            let e = try dataset.read(seed: seed)
            for t in 0..<e.steps where e.bodyCount == g.nodeCount {
                let f = FrameInput.episode(e, contacts[seed]!, step: t)
                let targets = FrameInput.targets(e, step: t, history: f.history)
                let want = FeatureBuilder.graph(BodyConstants.of(specs[seed]!, PileScene.world(specs[seed]!)), f, targets: targets)
                if want.nodes.map(\.bitPattern) == g.nodes.map(\.bitPattern) {
                    XCTAssertEqual(g.targets.map(\.bitPattern), want.targets.map(\.bitPattern))
                    found = true
                }
            }
        }
        XCTAssertTrue(found, "the sampled graph should be one of the episodes' steps")
    }

    func testTheNormaliserFitsWithoutNoise() throws {
        let loader = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: 2, noise: .init(linear: 1, angular: 1), seed: 4)
        let n = try loader.fitNormaliser(graphs: 12)
        XCTAssertEqual(n.nodeMean.count, FeatureLayout.node)
        XCTAssertEqual(n.targetStd.count, FeatureLayout.target)
        XCTAssertLessThan(n.targetStd.max()!, 5, "noise of 1 m/s would show here")
    }
}
