import Foundation
import MLX
import MLXNN

/// Linear, ReLU, Linear, LayerNorm: the GNS block every encoder and update uses.
final class GNNBlock: Module {
    let first: Linear
    let second: Linear
    let norm: LayerNorm

    init(_ inputs: Int, _ width: Int) {
        first = Linear(inputs, width)
        second = Linear(width, width)
        norm = LayerNorm(dimensions: width)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        norm(second(relu(first(x))))
    }
}

/// One round of message passing: its own edge and node updates.
final class GNNRound: Module {
    let edgeUpdate: GNNBlock
    let nodeUpdate: GNNBlock

    init(width: Int) {
        edgeUpdate = GNNBlock(3 * width, width)
        nodeUpdate = GNNBlock(2 * width, width)
        super.init()
    }
}

/// The contact graph network (GNS, encode-process-decode): nodes and edges are encoded to latents, `rounds` rounds of
/// message passing update the edges from their ends and the nodes from the sum of their incoming edges (both with
/// residuals), and a decoder turns each node's latent into its normalised target.
package final class ContactGNN: Module, SurrogateNetwork {
    package struct Config: Codable {
        package var width: Int
        package var rounds: Int
        package init(width: Int, rounds: Int) {
            self.width = width
            self.rounds = rounds
        }
    }

    package let config: Config
    let nodeEncoder: GNNBlock
    let edgeEncoder: GNNBlock
    let processors: [GNNRound]
    let decoderHidden: Linear
    let decoderOut: Linear

    package init(width: Int = 128, rounds: Int = 8) {
        config = Config(width: width, rounds: rounds)
        nodeEncoder = GNNBlock(FeatureLayout.node, width)
        edgeEncoder = GNNBlock(FeatureLayout.edge, width)
        processors = (0..<rounds).map { _ in GNNRound(width: width) }
        decoderHidden = Linear(width, width)
        decoderOut = Linear(width, FeatureLayout.target)
        super.init()
    }

    package func callAsFunction(_ g: GraphTensors) -> MLXArray {
        var h = nodeEncoder(g.nodes)
        let n = g.nodeCount
        if g.edgeCount > 0 {
            // The batch's extra zero row is only the neighbour MLP's.
            var e = edgeEncoder(g.edges[0..<g.edgeCount])
            for round in processors {
                let message = round.edgeUpdate(concatenated([e, h[g.senders], h[g.receivers]], axis: -1))
                e = e + message
                let summed: MLXArray
                if let incoming = g.incoming {
                    // (In a fixed order: GraphTensors.incoming.)
                    summed = concatenated([e, MLXArray.zeros([1, config.width])], axis: 0)[incoming].sum(axis: 1)
                } else {
                    summed = MLXArray.zeros([n, config.width]).at[g.receivers].add(e)
                }
                h = h + round.nodeUpdate(concatenated([h, summed], axis: -1))
            }
        } else {
            // No edges: the aggregate is 0 everywhere.
            let zeros = MLXArray.zeros([n, config.width])
            for round in processors {
                h = h + round.nodeUpdate(concatenated([h, zeros], axis: -1))
            }
        }
        return decoderOut(relu(decoderHidden(h)))
    }
}
