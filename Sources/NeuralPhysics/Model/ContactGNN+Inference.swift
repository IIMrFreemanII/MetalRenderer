import Foundation
import MLX
import MLXNN

/// The contact GNN's forward for stepping, no gradients: `ContactGNN.callAsFunction`'s network and arithmetic in fewer,
/// smaller GPU passes (what the app's stepper and the evaluation run; training runs the module).
///
/// A round of message passing was 19 passes, each writing its result to memory for the next: concatenating [e, h_s,
/// h_r] per edge, two gathers, the incoming messages gathered into [N, Kin, W] and summed, adds, ReLUs and norms apart.
/// Here it is 10:
/// * the edge update's first layer over [e, h_s, h_r] is three products, and the node parts are taken per node, before
///   the gather (N rows, not E): `p = h · [W_s W_r]`, `a = e · W_e + b`;
/// * one kernel gathers and adds them with the ReLU (`edgeKernel`);
/// * one kernel adds LayerNorm's result to the residual (`normKernel`), for the edges and for the nodes;
/// * one kernel sums each node's incoming edges in their fixed order (as `GraphTensors.incoming`: no atomics, the same
///   bits every call) and writes them beside h as the node update's input (`nodeKernel`).
/// The sums and norms accumulate in float. Outputs match the module's to about 1e-5 (float32; ContactGNNTests).
/// M4 Max, a real step's graph (`bench-network`): 256 bodies 1.37 → 0.94 ms, 1024 2.63 → 1.45, 4096 8.7 → 3.5,
/// 16384 40.4 → 15.2.
///
/// On the CPU (MLX's CPU device has no custom kernels) it runs the module.
package final class GNNInference: SurrogateNetwork {
    /// How the weights are stored and the arithmetic done (the weights' count and the network the same):
    /// * float32: 4 bytes a weight;
    /// * float16, bfloat16: 2 bytes, the latents in that type too (sums and norms accumulate in float);
    /// * int8, int4: MLX's affine group quantization (groups of 64 inputs, each a float scale and offset), the latents
    ///   in float32; the encoders' first layers (41 and 19 inputs, no whole groups) stay float32.
    package enum Precision: String, CaseIterable {
        case float32, float16, bfloat16, int8, int4
        var dtype: DType {
            switch self {
            case .float16: return .float16
            case .bfloat16: return .bfloat16
            default: return .float32
            }
        }
        var bits: Int? { self == .int8 ? 8 : self == .int4 ? 4 : nil }
    }

    static let groupSize = 64

    struct Dense {
        /// [in, out] (transposed for matmul), or quantized: [out, in] packed, with `scales` and `offsets` per group.
        let w: MLXArray
        let scales: MLXArray?, offsets: MLXArray?
        let bits: Int
        let b: MLXArray?
        /// `weight` [out, in], `bias` [out].
        init(weight: MLXArray, bias: MLXArray?, _ p: Precision) {
            if let bits = p.bits, weight.dim(1) % GNNInference.groupSize == 0 {
                let q = quantized(weight, groupSize: GNNInference.groupSize, bits: bits)
                w = q.wq
                scales = q.scales
                offsets = q.biases
                self.bits = bits
            } else {
                w = weight.T.asType(p.dtype)
                scales = nil
                offsets = nil
                bits = 0
            }
            b = bias?.asType(p.dtype)
        }
        init(_ l: Linear, _ p: Precision, columns: Range<Int>? = nil, bias: Bool = true) {
            self.init(weight: columns.map { l.weight[0..., $0] } ?? l.weight, bias: bias ? l.bias : nil, p)
        }
        func callAsFunction(_ x: MLXArray) -> MLXArray {
            if let scales {
                let y = quantizedMatmul(x, w, scales: scales, biases: offsets, transpose: true, groupSize: GNNInference.groupSize, bits: bits)
                return b.map { y + $0 } ?? y
            }
            if let b { return addMM(b, x, w) }
            return matmul(x, w)
        }
        var arrays: [MLXArray] { [w] + [scales, offsets, b].compactMap { $0 } }
        /// Bytes its weights take as stored.
        var bytes: Int { arrays.reduce(0) { $0 + $1.nbytes } }
    }

    struct Norm {
        let w: MLXArray, b: MLXArray, eps: Float
        init(_ n: LayerNorm, _ t: DType) {
            w = (n.weight ?? MLXArray.ones([n.dimensions])).asType(t)
            b = (n.bias ?? MLXArray.zeros([n.dimensions])).asType(t)
            eps = n.eps
        }
        func callAsFunction(_ x: MLXArray) -> MLXArray { MLXFast.layerNorm(x, weight: w, bias: b, eps: eps) }
    }

    struct Block {
        let first: Dense, second: Dense, norm: Norm
        init(_ b: GNNBlock, _ p: Precision) {
            first = Dense(b.first, p)
            second = Dense(b.second, p)
            norm = Norm(b.norm, p.dtype)
        }
        func callAsFunction(_ x: MLXArray) -> MLXArray { norm(second(relu(first(x)))) }
    }

    struct Round {
        let edgeE: Dense, edgeSecond: Dense, edgeNorm: Norm
        /// h -> [N, 2W]: the edge update's sender and receiver parts side by side.
        let edgeSR: Dense
        let node: Block
        init(_ r: GNNRound, width w: Int, _ p: Precision) {
            let first = r.edgeUpdate.first
            edgeE = Dense(first, p, columns: 0..<w)
            edgeSR = Dense(weight: concatenated([first.weight[0..., w..<(2 * w)], first.weight[0..., (2 * w)..<(3 * w)]], axis: 0),
                           bias: nil, p)
            edgeSecond = Dense(r.edgeUpdate.second, p)
            edgeNorm = Norm(r.edgeUpdate.norm, p.dtype)
            node = Block(r.nodeUpdate, p)
        }
    }

    /// The module (the CPU's forward).
    let module: ContactGNN
    package let precision: Precision
    let dtype: DType
    let width: Int
    let nodeEncoder: Block, edgeEncoder: Block
    let rounds: [Round]
    let decoderHidden: Dense, decoderOut: Dense
    let normKernel: MLXFast.MLXFastKernel
    /// The edges' padded count: the largest bucket yet (`padded`), down only once the edges fit in half of it, so
    /// that a growing pile's sizes don't come back to smaller buckets whose buffers are gone.
    private var edgeCapacity = 0
    /// Bytes the weights take as stored (the norms' included).
    package let weightBytes: Int

    /// `m`'s weights as they are now (a copy: later training doesn't reach it), in `precision`.
    package init(_ m: ContactGNN, precision: Precision = .float32) {
        precondition(m.config.width % 32 == 0, "normKernel: a simdgroup a row")
        module = m
        self.precision = precision
        dtype = precision.dtype
        let w = m.config.width
        width = w
        nodeEncoder = Block(m.nodeEncoder, precision)
        edgeEncoder = Block(m.edgeEncoder, precision)
        rounds = m.processors.map { Round($0, width: w, precision) }
        decoderHidden = Dense(m.decoderHidden, precision)
        decoderOut = Dense(m.decoderOut, precision)
        normKernel = GNNInference.normKernel(eps: m.processors.first?.edgeUpdate.norm.eps ?? 1e-5)
        var dense: [Dense] = [decoderHidden, decoderOut], norms: [Norm] = []
        for b in [nodeEncoder, edgeEncoder] { dense += [b.first, b.second]; norms.append(b.norm) }
        for r in rounds {
            dense += [r.edgeE, r.edgeSR, r.edgeSecond, r.node.first, r.node.second]
            norms += [r.edgeNorm, r.node.norm]
        }
        let all = dense.flatMap(\.arrays) + norms.flatMap { [$0.w, $0.b] }
        eval(all)
        weightBytes = all.reduce(0) { $0 + $1.nbytes }
    }

    /// relu(a + p[sender, :W] + p[receiver, W:]) per edge: the edge update's first layer, its node parts gathered.
    static let edgeKernel = MLXFast.metalKernel(
        name: "gnn_edge_pre", inputNames: ["a", "p", "senders", "receivers"], outputNames: ["out"],
        source: """
            uint c = thread_position_in_grid.x, j = thread_position_in_grid.y;
            uint W = a_shape[1];
            if (c >= W || j >= a_shape[0]) return;
            uint s = uint(senders[j]), r = uint(receivers[j]);
            T v = a[j * W + c] + p[s * 2 * W + c];
            v = v + p[r * 2 * W + W + c];
            out[j * W + c] = max(v, T(0));
            """)

    /// x + LayerNorm(m) (weight g, bias b) per row: a simdgroup a row, PER columns a lane, in float.
    static func normKernel(eps: Float) -> MLXFast.MLXFastKernel {
        MLXFast.metalKernel(
            name: "gnn_norm_residual", inputNames: ["x", "m", "g", "b"], outputNames: ["out"],
            source: """
                uint lane = thread_position_in_threadgroup.x, r = thread_position_in_grid.y;
                uint W = m_shape[1];
                if (r >= m_shape[0]) return;
                float v[PER];
                float s = 0;
                for (int i = 0; i < PER; i++) { v[i] = float(m[r * W + lane + 32 * i]); s += v[i]; }
                float mean = simd_sum(s) / float(W);
                float q = 0;
                for (int i = 0; i < PER; i++) { float d = v[i] - mean; q += d * d; }
                float inv = metal::precise::rsqrt(simd_sum(q) / float(W) + \(eps));
                for (int i = 0; i < PER; i++) {
                    uint c = lane + 32 * i;
                    out[r * W + c] = T(float(x[r * W + c]) + (v[i] - mean) * inv * float(g[c]) + float(b[c]));
                }
                """)
    }

    /// [h, Σ incoming e] per node, the sum in the edges' order (`incoming`, padded with E, the real edges' `count`), in
    /// float: the node update's input.
    static let nodeKernel = MLXFast.metalKernel(
        name: "gnn_node_input", inputNames: ["h", "e", "incoming", "count"], outputNames: ["out"],
        source: """
            uint c = thread_position_in_grid.x, n = thread_position_in_grid.y;
            uint W = h_shape[1], K = incoming_shape[1], E = uint(count[0]);
            if (c >= W || n >= h_shape[0]) return;
            float s = 0;
            for (uint k = 0; k < K; k++) {
                uint j = uint(incoming[n * K + k]);
                if (j >= E) break;
                s += float(e[j * W + c]);
            }
            out[n * 2 * W + c] = h[n * W + c];
            out[n * 2 * W + W + c] = T(s);
            """)

    /// `count` rounded up to a multiple of a power of two between 1/32 and 1/16 of it (at least 256): the edge arrays'
    /// sizes then repeat from step to step. MLX's buffer cache gives a buffer to an array only up to two pages larger
    /// than it asks, so with every step's own edge count each of a round's [E, W] arrays had a new buffer allocated,
    /// and a step took twice as long (4096 bodies, the graphs of 8 steps in turn: 9.3 ms against 4.2 for one graph
    /// again and again).
    static func padded(_ count: Int) -> Int {
        let step = max(256, 1 << max(0, (Int.bitWidth - count.leadingZeroBitCount) - 5))
        return (count + step - 1) / step * step
    }

    func normResidual(_ x: MLXArray, _ m: MLXArray, _ n: Norm) -> MLXArray {
        let rows = m.dim(0), w = width
        return normKernel([x, m, n.w, n.b], template: [("T", dtype), ("PER", w / 32)], grid: (32, rows, 1), threadGroup: (32, 8, 1),
                          outputShapes: [[rows, w]], outputDTypes: [dtype])[0]
    }

    package func callAsFunction(_ g: GraphTensors) -> MLXArray {
        if Device.defaultDevice().deviceType == .cpu { return module(g) }
        let t = dtype, w = width, n = g.nodeCount, E = g.edgeCount
        var h = nodeEncoder(g.nodes.asType(t))
        if E > 0, let incoming = g.incoming {
            let rows = (min(w, 256), max(1, 256 / w), 1)
            // The edges padded to a bucket (`padded`), the padding's ends node 0 and in no node's sum. (The batch's extra
            // zero edge row is only the neighbour MLP's.)
            let bucket = GNNInference.padded(E)
            if bucket > edgeCapacity || 2 * bucket < edgeCapacity { edgeCapacity = bucket }
            let P = edgeCapacity
            var edges = g.edges[0..<E], senders = g.senders, receivers = g.receivers
            if P > E {
                edges = concatenated([edges, MLXArray.zeros([P - E, edges.dim(1)], dtype: edges.dtype)], axis: 0)
                let none = MLXArray.zeros([P - E], dtype: .int32)
                senders = concatenated([senders, none], axis: 0)
                receivers = concatenated([receivers, none], axis: 0)
            }
            let count = MLXArray([Int32(E)])
            var e = edgeEncoder(edges.asType(t))
            for r in rounds {
                let p = r.edgeSR(h)
                let x = GNNInference.edgeKernel([r.edgeE(e), p, senders, receivers], template: [("T", t)], grid: (w, P, 1),
                                                threadGroup: rows, outputShapes: [[P, w]], outputDTypes: [t])[0]
                e = normResidual(e, r.edgeSecond(x), r.edgeNorm)
                let hs = GNNInference.nodeKernel([h, e, incoming, count], template: [("T", t)], grid: (w, n, 1), threadGroup: rows,
                                                 outputShapes: [[n, 2 * w]], outputDTypes: [t])[0]
                h = normResidual(h, r.node.second(relu(r.node.first(hs))), r.node.norm)
            }
        } else {
            // No edges: the sum is 0 everywhere.
            let zeros = MLXArray.zeros([n, w], dtype: t)
            for r in rounds { h = h + r.node(concatenated([h, zeros], axis: -1)) }
        }
        return decoderOut(relu(decoderHidden(h))).asType(.float32)
    }
}
