import Foundation
import MLX
import MLXNN

/// The neighbour MLP: each body takes its nearest edges (`FeatureLayout.neighbours`, padded and masked), a shared edge
/// MLP runs per edge, the results are pooled (mean and max, body edges and static edges apart) and joined with the
/// node's features into an MLP that gives the 6 targets. No scatter: it batches as plain matmuls.
package final class NeighbourMLP: Module, SurrogateNetwork {
    package struct Config: Codable, Equatable {
        package var edgeWidth: Int
        package var width: Int
        package var layers: Int
        package init(edgeWidth: Int, width: Int, layers: Int) {
            self.edgeWidth = edgeWidth
            self.width = width
            self.layers = layers
        }
    }

    package let config: Config
    let edge1: Linear
    let edge2: Linear
    let hidden: [Linear]
    let output: Linear

    package init(edgeWidth: Int = 64, width: Int = 256, layers: Int = 3) {
        config = Config(edgeWidth: edgeWidth, width: width, layers: layers)
        edge1 = Linear(FeatureLayout.edge, edgeWidth)
        edge2 = Linear(edgeWidth, edgeWidth)
        var h: [Linear] = []
        for i in 0..<layers { h.append(Linear(i == 0 ? FeatureLayout.node + 4 * edgeWidth : width, width)) }
        hidden = h
        output = Linear(layers == 0 ? FeatureLayout.node + 4 * edgeWidth : width, FeatureLayout.target)
        super.init()
    }

    package convenience init(config: Config) {
        self.init(edgeWidth: config.edgeWidth, width: config.width, layers: config.layers)
    }

    /// Parameters in all.
    package var parameterCount: Int { parameters().flattened().reduce(0) { $0 + $1.1.size } }

    package func callAsFunction(_ g: GraphTensors) -> MLXArray {
        let k = FeatureLayout.neighbours, kb = FeatureLayout.neighbourBodies
        let mask = g.neighbourMask[.ellipsis, .newAxis]                    // [N, K, 1]
        var e = g.edges[g.neighbours]                                      // [N, K, edge]
        e = relu(edge1(e))
        e = relu(edge2(e)) * mask                                          // [N, K, edgeWidth]

        func pool(_ x: MLXArray, _ m: MLXArray) -> [MLXArray] {
            let count = m.sum(axis: 1)                                     // [N, 1]
            let mean = x.sum(axis: 1) / maximum(count, MLXArray(Float(1)))
            let big = MLX.where(m .> 0, x, MLXArray(Float(-1e9))).max(axis: 1)
            return [mean, MLX.where(count .> 0, big, MLXArray(Float(0)))]
        }
        var parts = [g.nodes]
        parts += pool(e[0..., 0..<kb], mask[0..., 0..<kb])
        parts += pool(e[0..., kb..<k], mask[0..., kb..<k])
        var x = concatenated(parts, axis: -1)
        for layer in hidden { x = relu(layer(x)) }
        return output(x)
    }
}
