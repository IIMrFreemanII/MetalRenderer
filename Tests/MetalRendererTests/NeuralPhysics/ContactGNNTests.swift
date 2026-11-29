import XCTest
import MLX
import MLXNN
@testable import NeuralPhysics

final class ContactGNNTests: XCTestCase {
    /// A random batch of `graphs` graphs of `nodesPer` nodes and `edgesPer` edges each.
    private func batch(graphs: Int, nodesPer: Int, edgesPer: Int, seed: UInt64) -> GraphBatch {
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        var parts: [GraphBatch] = []
        for _ in 0..<graphs {
            var b = GraphBatch()
            b.nodeCount = nodesPer
            b.edgeCount = edgesPer
            b.nodes = (0..<nodesPer * FeatureLayout.node).map { _ in next() }
            b.edges = (0..<edgesPer * FeatureLayout.edge).map { _ in next() }
            for k in 0..<edgesPer {
                b.senders.append(Int32(k % nodesPer))
                b.receivers.append(Int32((k * 3 + 1) % nodesPer))
            }
            b.moving = [Float](repeating: 1, count: nodesPer)
            b.targets = (0..<nodesPer * FeatureLayout.target).map { _ in next() }
            b.nodeStarts = [0, Int32(nodesPer)]
            parts.append(b)
        }
        return GraphBatch.concat(parts)
    }

    private func tensors(_ b: GraphBatch) -> GraphTensors {
        let n = b.nodeCount, e = b.edgeCount
        return GraphTensors(
            nodes: MLXArray(b.nodes, [n, FeatureLayout.node]),
            edges: MLXArray(b.edges + [Float](repeating: 0, count: FeatureLayout.edge), [e + 1, FeatureLayout.edge]),
            senders: MLXArray(b.senders), receivers: MLXArray(b.receivers),
            neighbours: MLXArray([Int32](repeating: Int32(e), count: n * FeatureLayout.neighbours),
                                 [n, FeatureLayout.neighbours]),
            neighbourMask: MLXArray.zeros([n, FeatureLayout.neighbours]),
            moving: MLXArray(b.moving, [n, 1]),
            targets: MLXArray(b.targets, [n, FeatureLayout.target]),
            nodeCount: n, edgeCount: e)
    }

    func testOutputShape() {
        Device.withDefaultDevice(.cpu) {
            let net = ContactGNN(width: 16, rounds: 2)
            let out = net(tensors(batch(graphs: 2, nodesPer: 5, edgesPer: 7, seed: 1)))
            XCTAssertEqual(out.shape, [10, FeatureLayout.target])
        }
    }

    /// The incoming lists (GraphTensors.incoming: a sum in a fixed order) give the scatter-add's output, and the
    /// lists hold each node's edges in order, padded with the zero row.
    func testIncomingListsSumAsTheScatterDoes() {
        let (lists, width) = GraphTensors.incomingLists(receivers: [2, 0, 2, 1, 2], nodeCount: 4, edgeCount: 5)
        XCTAssertEqual(width, 3)
        XCTAssertEqual(lists, [1, 5, 5, 3, 5, 5, 0, 2, 4, 5, 5, 5])
        Device.withDefaultDevice(.cpu) {
            let net = ContactGNN(width: 16, rounds: 3)
            let b = batch(graphs: 2, nodesPer: 6, edgesPer: 11, seed: 4)
            var g = tensors(b)
            let scattered = net(g)
            g.incoming = GraphTensors.incomingArray(receivers: b.receivers, nodeCount: b.nodeCount, edgeCount: b.edgeCount)
            let summed = net(g)
            eval(scattered, summed)
            for (x, y) in zip(scattered.asArray(Float.self), summed.asArray(Float.self)) { XCTAssertEqual(x, y, accuracy: 1e-4) }
        }
    }

    func testNoEdges() {
        Device.withDefaultDevice(.cpu) {
            let net = ContactGNN(width: 16, rounds: 2)
            let out = net(tensors(batch(graphs: 1, nodesPer: 4, edgesPer: 0, seed: 2)))
            eval(out)
            XCTAssertEqual(out.shape, [4, FeatureLayout.target])
            XCTAssertFalse(out.asArray(Float.self).contains { !$0.isFinite })
        }
    }

    func testPermutationEquivariance() {
        Device.withDefaultDevice(.cpu) {
            let net = ContactGNN(width: 16, rounds: 3)
            let b = batch(graphs: 1, nodesPer: 6, edgesPer: 9, seed: 3)
            // perm[old] = new
            let perm: [Int] = [3, 0, 5, 1, 4, 2]
            var p = b
            for old in 0..<b.nodeCount {
                let new = perm[old]
                for k in 0..<FeatureLayout.node {
                    p.nodes[new * FeatureLayout.node + k] = b.nodes[old * FeatureLayout.node + k]
                }
            }
            p.senders = b.senders.map { Int32(perm[Int($0)]) }
            p.receivers = b.receivers.map { Int32(perm[Int($0)]) }
            let a = net(tensors(b)), c = net(tensors(p))
            eval(a, c)
            let av = a.asArray(Float.self), cv = c.asArray(Float.self)
            let w = FeatureLayout.target
            var worst: Float = 0
            for old in 0..<b.nodeCount {
                for k in 0..<w { worst = max(worst, abs(av[old * w + k] - cv[perm[old] * w + k])) }
            }
            XCTAssertLessThan(worst, 1e-4)
        }
    }

    func testSGDStepLowersLoss() {
        Device.withDefaultDevice(.cpu) {
            let net = ContactGNN(width: 16, rounds: 2)
            let g = tensors(batch(graphs: 2, nodesPer: 5, edgesPer: 7, seed: 4))
            let loss = valueAndGrad(model: net) { (m: ContactGNN, x: MLXArray, y: MLXArray) -> MLXArray in
                mean(square(m(g) - y))
            }
            let dummy = MLXArray.zeros([1])
            let (before, grads) = loss(net, dummy, g.targets)
            eval(before)
            let params = net.parameters()
            let updated = params.mapValues(grads) { (p: MLXArray, d: MLXArray?) -> MLXArray in
                p - 0.1 * (d ?? MLXArray.zeros(like: p))
            }
            net.update(parameters: updated)
            let (after, _) = loss(net, dummy, g.targets)
            eval(after)
            XCTAssertLessThan(after.item(Float.self), before.item(Float.self))
        }
    }

    /// The stepper's forward (GNNInference: split layers, custom kernels, the edges padded) gives the module's output,
    /// with and without edges, the same bits every call, and runs the module on the CPU.
    func testInferenceGivesTheModulesOutput() {
        let net = ContactGNN(width: 64, rounds: 3)
        // 2 x 300 edges: padded to 768.
        let b = batch(graphs: 2, nodesPer: 40, edgesPer: 300, seed: 5)
        XCTAssertEqual(GNNInference.padded(b.edgeCount), 768)
        var g = tensors(b)
        g.incoming = GraphTensors.incomingArray(receivers: b.receivers, nodeCount: b.nodeCount, edgeCount: b.edgeCount)
        let none = batch(graphs: 1, nodesPer: 5, edgesPer: 0, seed: 6)
        var g0 = tensors(none)
        g0.incoming = GraphTensors.incomingArray(receivers: none.receivers, nodeCount: none.nodeCount, edgeCount: 0)
        let fast = GNNInference(net)
        for graph in [g, g0] {
            let want = net(graph), got = fast(graph), again = fast(graph)
            eval(want, got, again)
            XCTAssertEqual(got.shape, want.shape)
            var worst: Float = 0
            for (x, y) in zip(want.asArray(Float.self), got.asArray(Float.self)) { worst = max(worst, abs(x - y)) }
            XCTAssertLessThan(worst, 1e-4)
            XCTAssertEqual(got.asArray(Float.self).map(\.bitPattern), again.asArray(Float.self).map(\.bitPattern))
        }
        Device.withDefaultDevice(.cpu) {
            let want = net(g), got = fast(g)
            eval(want, got)
            XCTAssertEqual(got.asArray(Float.self), want.asArray(Float.self))
        }
    }

    /// Each precision runs, gives the same bits on every call, and the halves stay near the module's output.
    func testInferencePrecisions() {
        let net = ContactGNN(width: 64, rounds: 2)
        let b = batch(graphs: 1, nodesPer: 30, edgesPer: 200, seed: 7)
        var g = tensors(b)
        g.incoming = GraphTensors.incomingArray(receivers: b.receivers, nodeCount: b.nodeCount, edgeCount: b.edgeCount)
        let want = net(g)
        eval(want)
        let w = want.asArray(Float.self)
        for p in GNNInference.Precision.allCases {
            let fast = GNNInference(net, precision: p)
            let got = fast(g), again = fast(g)
            eval(got, again)
            let x = got.asArray(Float.self)
            XCTAssertEqual(got.shape, want.shape, "\(p)")
            XCTAssertFalse(x.contains { !$0.isFinite }, "\(p)")
            XCTAssertEqual(x.map(\.bitPattern), again.asArray(Float.self).map(\.bitPattern), "\(p)")
            let worst = zip(w, x).map { abs($0 - $1) }.max() ?? 0
            if p == .float32 { XCTAssertLessThan(worst, 1e-4) }
            if p == .float16 { XCTAssertLessThan(worst, 5e-2, "float16") }
        }
        XCTAssertLessThan(GNNInference(net, precision: .int8).weightBytes, GNNInference(net, precision: .float32).weightBytes / 2)
    }

    func testPaddedEdgeCounts() {
        var last = 0
        for n in [1, 255, 256, 257, 1000, 5000, 8191, 8192, 8193, 20000, 100_000] {
            let p = GNNInference.padded(n)
            XCTAssertGreaterThanOrEqual(p, n)
            XCTAssertLessThanOrEqual(p, n + max(255, n / 16), "\(n)")
            XCTAssertGreaterThanOrEqual(p, last)
            last = p
        }
    }

    func testParameterCount() {
        let net = ContactGNN()
        let count = net.parameters().flattened().reduce(0) { $0 + $1.1.size }
        print("ContactGNN parameters at 128 x 8:", count)
        XCTAssertGreaterThan(count, 0)
    }
}
