import XCTest
import MLX
import MLXNN
@testable import NeuralPhysics

/// Model/NeighbourMLP.swift and Weights.swift: shapes, masking, and a weights file that round-trips.
final class NeighbourMLPTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Device.setDefault(device: .cpu)
    }

    private let k = FeatureLayout.neighbours

    /// `nodes` bodies, `edges` real edges; node i's first `min(i, k)` neighbours are real (node 0 has none), cycling
    /// through the edges.
    private func tensors(nodes: Int, edges: Int, seed: UInt64 = 1) -> GraphTensors {
        MLXRandom.seed(seed)
        let e = MLXRandom.normal([edges, FeatureLayout.edge])
        let edgeRows = concatenated([e, MLXArray.zeros([1, FeatureLayout.edge])], axis: 0)
        var idx = [Int32](), mask = [Float]()
        for i in 0..<nodes {
            for j in 0..<k {
                let real = j < min(i, k)
                idx.append(real ? Int32((i * k + j) % edges) : Int32(edges))
                mask.append(real ? 1 : 0)
            }
        }
        return GraphTensors(
            nodes: MLXRandom.normal([nodes, FeatureLayout.node]), edges: edgeRows,
            senders: MLXArray([Int32](repeating: 0, count: edges)), receivers: MLXArray([Int32](repeating: 0, count: edges)),
            neighbours: MLXArray(idx, [nodes, k]), neighbourMask: MLXArray(mask, [nodes, k]),
            moving: MLXArray.ones([nodes, 1]), targets: MLXArray.zeros([nodes, FeatureLayout.target]),
            nodeCount: nodes, edgeCount: edges)
    }

    private func floats(_ a: MLXArray) -> [Float] { eval(a); return a.asArray(Float.self) }

    func testOutputShapeWithIsolatedNodes() {
        let net = NeighbourMLP()
        let out = net(tensors(nodes: 20, edges: 50))
        XCTAssertEqual(out.shape, [20, FeatureLayout.target])
        XCTAssertTrue(floats(out).allSatisfy { $0.isFinite })
        // Every node isolated: all masks 0.
        var g = tensors(nodes: 5, edges: 3)
        g.neighbours = MLXArray([Int32](repeating: 3, count: 5 * k), [5, k])
        g.neighbourMask = MLXArray.zeros([5, k])
        let iso = net(g)
        XCTAssertEqual(iso.shape, [5, FeatureLayout.target])
        XCTAssertTrue(floats(iso).allSatisfy { $0.isFinite })
    }

    func testMaskedEdgesDoNotMatter() {
        let net = NeighbourMLP()
        let g = tensors(nodes: 6, edges: 40)
        let before = floats(net(g))
        // The padding row (what every masked slot reads) changes.
        var h = g
        let junk = MLXRandom.normal([1, FeatureLayout.edge]) * 100
        h.edges = concatenated([g.edges[0..<40], junk], axis: 0)
        XCTAssertEqual(floats(net(h)), before)
        // A real edge that no node's mask reaches changes.
        var used = Set<Int>()
        for i in 0..<6 { for j in 0..<min(i, k) { used.insert((i * k + j) % 40) } }
        let spare = (0..<40).first { !used.contains($0) }!
        let rows = g.edges[0..<41]  // a copy: MLXArray subscript set is non-mutating on the reference
        rows[spare] = MLXRandom.normal([FeatureLayout.edge]) * 50
        h.edges = rows
        XCTAssertEqual(floats(net(h)), before)
    }

    func testSaveLoadRoundTrip() throws {
        let net = NeighbourMLP(edgeWidth: 16, width: 32, layers: 2)
        let g = tensors(nodes: 8, edges: 30)
        let before = floats(net(g))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NeighbourMLPTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("net.safetensors")
        let config = try JSONEncoder().encode(net.config)
        let normaliser = Data(#"{"mean":[1,2]}"#.utf8)
        try SurrogateFile.save(net, kind: .mlp, config: config, normaliser: normaliser, to: url)

        let loaded = try SurrogateFile.load(url: url)
        XCTAssertEqual(loaded.kind, .mlp)
        XCTAssertEqual(loaded.configJSON, config)
        XCTAssertEqual(loaded.normaliserJSON, normaliser)
        let cfg = try JSONDecoder().decode(NeighbourMLP.Config.self, from: loaded.configJSON)
        XCTAssertEqual(cfg, net.config)

        let copy = NeighbourMLP(config: cfg)
        XCTAssertNotEqual(floats(copy(g)), before)
        try SurrogateFile.apply(loaded.arrays, to: copy)
        XCTAssertEqual(floats(copy(g)), before)
    }

    func testApplyRefusesMissingKeyAndWrongShape() throws {
        let net = NeighbourMLP(edgeWidth: 8, width: 8, layers: 1)
        var arrays: [String: MLXArray] = [:]
        for (key, value) in net.parameters().flattened() { arrays[key] = value }
        var missing = arrays
        let dropped = missing.keys.sorted().first!
        missing[dropped] = nil
        XCTAssertThrowsError(try SurrogateFile.apply(missing, to: NeighbourMLP(edgeWidth: 8, width: 8, layers: 1)))
        var wrong = arrays
        wrong[dropped] = MLXArray.zeros([3, 3])
        XCTAssertThrowsError(try SurrogateFile.apply(wrong, to: NeighbourMLP(edgeWidth: 8, width: 8, layers: 1)))
        var extra = arrays
        extra["bogus"] = MLXArray.zeros([1])
        XCTAssertThrowsError(try SurrogateFile.apply(extra, to: NeighbourMLP(edgeWidth: 8, width: 8, layers: 1)))
        XCTAssertNoThrow(try SurrogateFile.apply(arrays, to: NeighbourMLP(edgeWidth: 8, width: 8, layers: 1)))
    }

    func testParameterCountAtDefaults() {
        let n = NeighbourMLP().parameterCount
        print("NeighbourMLP default parameters:", n)
        let e = FeatureLayout.edge, w = 64, i = FeatureLayout.node + 4 * w
        XCTAssertEqual(n, (e * w + w) + (w * w + w) + (i * 256 + 256) + 2 * (256 * 256 + 256) + (256 * 6 + 6))
    }
}
