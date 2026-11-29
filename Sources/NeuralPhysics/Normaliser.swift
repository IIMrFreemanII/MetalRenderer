import Foundation
import MLX

/// Per channel, the mean and the spread of the inputs and targets over a training set: what the networks see is
/// (x - mean) / std. Kept with the weights (SurrogateFile's "normaliser" metadata), so the runtime scales the same.
package struct Normaliser: Codable, Equatable {
    package var nodeMean: [Float], nodeStd: [Float]
    package var edgeMean: [Float], edgeStd: [Float]
    package var targetMean: [Float], targetStd: [Float]

    /// No scaling (mean 0, std 1).
    package static var identity: Normaliser {
        Normaliser(nodeMean: .init(repeating: 0, count: FeatureLayout.node), nodeStd: .init(repeating: 1, count: FeatureLayout.node),
                   edgeMean: .init(repeating: 0, count: FeatureLayout.edge), edgeStd: .init(repeating: 1, count: FeatureLayout.edge),
                   targetMean: .init(repeating: 0, count: FeatureLayout.target), targetStd: .init(repeating: 1, count: FeatureLayout.target))
    }

    /// From these graphs: every node, every edge, and the targets of the moving nodes only. A channel that never
    /// changes keeps a spread of 1 (it is then 0 in training, and a value it never had shows as its difference).
    package static func fit(_ graphs: [GraphBatch]) -> Normaliser {
        func stats(_ width: Int, _ rows: (GraphBatch) -> [(Int, [Float])]) -> ([Float], [Float]) {
            var sum = [Double](repeating: 0, count: width), squares = sum, n = 0.0
            for g in graphs {
                for (start, data) in rows(g) {
                    for k in 0..<width {
                        let x = Double(data[start + k])
                        sum[k] += x
                        squares[k] += x * x
                    }
                    n += 1
                }
            }
            guard n > 0 else { return (.init(repeating: 0, count: width), .init(repeating: 1, count: width)) }
            let mean = sum.map { $0 / n }
            let std = zip(squares, mean).map { s, m -> Double in
                let v = max(s / n - m * m, 0).squareRoot()
                return v < 1e-6 ? 1 : v
            }
            return (mean.map(Float.init), std.map(Float.init))
        }
        let (nm, ns) = stats(FeatureLayout.node) { g in (0..<g.nodeCount).map { ($0 * FeatureLayout.node, g.nodes) } }
        let (em, es) = stats(FeatureLayout.edge) { g in (0..<g.edgeCount).map { ($0 * FeatureLayout.edge, g.edges) } }
        let (tm, ts) = stats(FeatureLayout.target) { g in
            (0..<g.nodeCount).filter { g.moving[$0] > 0 }.map { ($0 * FeatureLayout.target, g.targets) }
        }
        return Normaliser(nodeMean: nm, nodeStd: ns, edgeMean: em, edgeStd: es, targetMean: tm, targetStd: ts)
    }

    /// The batch scaled, as the networks take it. Targets of nodes that don't move are 0.
    package func tensors(_ g: GraphBatch) -> GraphTensors {
        if g.normalised { return Normaliser.wrap(g) }
        func scaled(_ data: [Float], _ width: Int, _ mean: [Float], _ std: [Float], rows: Int) -> [Float] {
            var out = data
            for r in 0..<rows {
                for k in 0..<width { out[r * width + k] = (data[r * width + k] - mean[k]) / std[k] }
            }
            return out
        }
        let N = g.nodeCount, E = g.edgeCount, K = FeatureLayout.neighbours
        let nodes = scaled(g.nodes, FeatureLayout.node, nodeMean, nodeStd, rows: N)
        let edges = scaled(g.edges, FeatureLayout.edge, edgeMean, edgeStd, rows: E) + [Float](repeating: 0, count: FeatureLayout.edge)
        var targets = scaled(g.targets, FeatureLayout.target, targetMean, targetStd, rows: N)
        for i in 0..<N where g.moving[i] == 0 {
            for k in 0..<FeatureLayout.target { targets[i * FeatureLayout.target + k] = 0 }
        }
        let neighbours = g.neighbours.map { $0 < 0 ? Int32(E) : $0 }
        let mask = g.neighbours.map { $0 < 0 ? Float(0) : 1 }
        return GraphTensors(nodes: MLXArray(nodes, [N, FeatureLayout.node]),
                            edges: MLXArray(edges, [E + 1, FeatureLayout.edge]),
                            senders: MLXArray(g.senders, [E]),
                            receivers: MLXArray(g.receivers, [E]),
                            neighbours: MLXArray(neighbours, [N, K]),
                            neighbourMask: MLXArray(mask, [N, K]),
                            moving: MLXArray(g.moving, [N, 1]),
                            targets: MLXArray(targets, [N, FeatureLayout.target]),
                            nodeCount: N, edgeCount: E, radii: g.radii.count == N && N > 0 ? MLXArray(g.radii, [N, 1]) : nil,
                            incoming: GraphTensors.incomingArray(receivers: g.receivers, nodeCount: N, edgeCount: E))
    }

    /// A batch the writer scaled already, as arrays.
    static func wrap(_ g: GraphBatch) -> GraphTensors {
        let N = g.nodeCount, E = g.edgeCount, K = FeatureLayout.neighbours
        let mask = g.neighbours.map { $0 >= Int32(E) ? Float(0) : 1 }
        return GraphTensors(nodes: MLXArray(g.nodes, [N, FeatureLayout.node]), edges: MLXArray(g.edges, [E + 1, FeatureLayout.edge]),
                            senders: MLXArray(g.senders, [E]), receivers: MLXArray(g.receivers, [E]),
                            neighbours: MLXArray(g.neighbours, [N, K]), neighbourMask: MLXArray(mask, [N, K]),
                            moving: MLXArray(g.moving, [N, 1]), targets: MLXArray(g.targets, [N, FeatureLayout.target]),
                            nodeCount: N, edgeCount: E, radii: g.radii.count == N && N > 0 ? MLXArray(g.radii, [N, 1]) : nil,
                            incoming: GraphTensors.incomingArray(receivers: g.receivers, nodeCount: N, edgeCount: E))
    }

    /// A network's output ([N, target], scaled) in m/s and rad/s.
    package func targets(_ out: MLXArray) -> MLXArray {
        out * MLXArray(targetStd, [1, FeatureLayout.target]) + MLXArray(targetMean, [1, FeatureLayout.target])
    }
}
