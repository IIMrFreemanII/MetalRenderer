import Foundation
import MLX

/// The widths of the surrogate's inputs and outputs (Features.swift builds them; the networks read them).
package enum FeatureLayout {
    /// Per body: step velocity and angular velocity now and the 2 steps before (18), rotation's first two matrix
    /// columns (6), shape kind one-hot (3: box, sphere, cylinder), extents along the body's axes (3), log mass (1), log
    /// principal moments (3), friction and restitution (2), grab: held and the pull's vector (4), asleep (1).
    package static let node = 41
    /// Per edge, from its receiver's view: sender's centre less the receiver's and its length over their radii (4),
    /// separation (1), normal into the receiver (3), contact point from the receiver's centre (3) and from the
    /// sender's (3), contact count over the most (1), the sender's contact point's velocity less the receiver's (3),
    /// static (1).
    package static let edge = 19
    /// Per body: the change of step velocity and of step angular velocity over the step.
    package static let target = 6
    /// The neighbour MLP's edges per body: the nearest body edges, then the nearest static edges (by separation).
    package static let neighbourBodies = 12
    package static let neighbourStatics = 4
    package static var neighbours: Int { neighbourBodies + neighbourStatics }
}

/// One step's graph, or several concatenated (`concat`): plain arrays, not normalised.
package struct GraphBatch {
    package var nodeCount = 0
    package var edgeCount = 0
    /// [nodeCount x FeatureLayout.node].
    package var nodes: [Float] = []
    /// [edgeCount x FeatureLayout.edge].
    package var edges: [Float] = []
    /// [edgeCount]: the edge's sender and receiver nodes. A static edge's sender is its receiver (there is no static
    /// node; its edge's `static` feature is 1 and its sender-side features are 0).
    package var senders: [Int32] = []
    package var receivers: [Int32] = []
    /// [nodeCount x FeatureLayout.neighbours]: per node the edges it receives for the neighbour MLP, -1 for none.
    package var neighbours: [Int32] = []
    /// [nodeCount]: 1 where the body moves this step (its target counts), else 0.
    package var moving: [Float] = []
    /// [nodeCount x FeatureLayout.target]: 0 where not moving.
    package var targets: [Float] = []
    /// [nodeCount]: each body's spin radius (`FeatureBuilder.spinRadius`: what its angular velocities and targets are
    /// scaled by), for losses that need its spin in rad/s.
    package var radii: [Float] = []
    /// Where each graph's nodes start (and the end): [graphs + 1].
    package var nodeStarts: [Int32] = [0]
    /// Scaled already, as the networks take it (GraphWriter with a normaliser): the edges have the extra zero row
    /// and a missing neighbour is `edgeCount` (GraphTensors' layout). `concat` takes unscaled ones only.
    package var normalised = false

    package init() {}

    /// Graphs one after another: indices shifted to the concatenation's.
    package static func concat(_ parts: [GraphBatch]) -> GraphBatch {
        var out = GraphBatch()
        for g in parts {
            precondition(!g.normalised, "concat takes unscaled graphs")
            let n = Int32(out.nodeCount), e = Int32(out.edgeCount)
            out.nodes += g.nodes
            out.edges += g.edges
            out.senders += g.senders.map { $0 + n }
            out.receivers += g.receivers.map { $0 + n }
            out.neighbours += g.neighbours.map { $0 < 0 ? -1 : $0 + e }
            out.moving += g.moving
            out.targets += g.targets
            out.radii += g.radii
            for k in 1..<g.nodeStarts.count { out.nodeStarts.append(g.nodeStarts[k] + n) }
            out.nodeCount += g.nodeCount
            out.edgeCount += g.edgeCount
        }
        return out
    }
}

/// A batch as the networks take it, normalised. `edges` has one more row than there are edges, all 0: where a node's
/// missing neighbours point (`neighbours` holds `edgeCount` for them, and `neighbourMask` 0).
package struct GraphTensors {
    package var nodes: MLXArray          // [N, node]
    package var edges: MLXArray          // [E + 1, edge]
    package var senders: MLXArray        // [E] int32
    package var receivers: MLXArray      // [E] int32
    package var neighbours: MLXArray     // [N, neighbours] int32
    package var neighbourMask: MLXArray  // [N, neighbours] float
    package var moving: MLXArray         // [N, 1] float
    package var targets: MLXArray        // [N, target]
    package var radii: MLXArray?         // [N, 1] (GraphBatch.radii), if the batch has them
    /// [N, Kin] int32: each node's incoming edges in the edges' order, then `edgeCount` (a zero row the GNN appends)
    /// up to the batch's most: what the GNN sums its messages over, in an order that doesn't change (a scatter-add
    /// on the GPU adds in whatever order its atomics land, so the same input gave other bits, and a replay drifted).
    package var incoming: MLXArray?
    package var nodeCount: Int
    package var edgeCount: Int

    package init(nodes: MLXArray, edges: MLXArray, senders: MLXArray, receivers: MLXArray, neighbours: MLXArray, neighbourMask: MLXArray,
                 moving: MLXArray, targets: MLXArray, nodeCount: Int, edgeCount: Int, radii: MLXArray? = nil, incoming: MLXArray? = nil) {
        self.nodes = nodes
        self.edges = edges
        self.senders = senders
        self.receivers = receivers
        self.neighbours = neighbours
        self.neighbourMask = neighbourMask
        self.moving = moving
        self.targets = targets
        self.radii = radii
        self.incoming = incoming
        self.nodeCount = nodeCount
        self.edgeCount = edgeCount
    }
}

extension GraphTensors {
    /// Per node its incoming edges (by `receivers`), in the edges' order, padded with `edgeCount` to the most any node
    /// has (at least 1): [nodeCount x width] and the width.
    package static func incomingLists(receivers: [Int32], nodeCount: Int, edgeCount: Int) -> ([Int32], Int) {
        var counts = [Int](repeating: 0, count: nodeCount)
        for r in receivers { counts[Int(r)] += 1 }
        let width = max(counts.max() ?? 0, 1)
        var lists = [Int32](repeating: Int32(edgeCount), count: nodeCount * width)
        var fill = [Int](repeating: 0, count: nodeCount)
        for (e, r) in receivers.enumerated() {
            let n = Int(r)
            lists[n * width + fill[n]] = Int32(e)
            fill[n] += 1
        }
        return (lists, width)
    }

    /// `incomingLists` as an array.
    package static func incomingArray(receivers: [Int32], nodeCount: Int, edgeCount: Int) -> MLXArray? {
        guard nodeCount > 0 else { return nil }
        let (lists, width) = incomingLists(receivers: receivers, nodeCount: nodeCount, edgeCount: edgeCount)
        return MLXArray(lists, [nodeCount, width])
    }
}

/// A network that steps the bodies: from a batch, every node's normalised target ([N, FeatureLayout.target]).
package protocol SurrogateNetwork: AnyObject {
    func callAsFunction(_ g: GraphTensors) -> MLXArray
}
