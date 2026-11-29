import Foundation
import Metal
import EngineCore
import Physics
import NeuralPhysics

extension NeuralGPUStepper {
    /// What the network's latents and matrices are stored in on the GPU. float16: the weights, e, h, p and the
    /// blocks' intermediates in half, as GNNInference's float16 keeps them (the products accumulate in float; the sums,
    /// biases, norms and the output are float). Measured (M4 Max, the network alone at 198 / 990 / 4158 / 16434 bodies):
    /// 0.24 / 0.51 / 1.46 / 4.61 ms against float32's 0.28 / 0.52 / 1.46 / 5.03, the output 0.026 from float32's
    /// (GNNInference's float16 is as far): the blocks aren't bound by memory, and the GPU multiplies half no faster. So
    /// the app's stepper is float32; float16 is here for GPUs where half pays.
    package enum Precision: String, CaseIterable {
        case float32, float16
        var size: Int { self == .float32 ? 4 : 2 }
    }

    /// The contact GNN's forward on the GPU (Shaders/NeuralStep.metal's network part): GNNInference's network as engine
    /// kernels, a round of message passing in two fused passes (`neuralEdgeBlock`, `neuralNodeBlock`: each block's two
    /// layers, its LayerNorm and residual, the gather or the incoming sum, and the next round's node parts, on 8 or 16
    /// rows at a time in threadgroup memory), the decoder one more (`neuralDecoder`). Its weights: the biases and norms
    /// from one float buffer (`GNNWeightPack`, with the encoders' first layers again at the end padded with zero rows to
    /// a multiple of 8, and the decoder's last padded to 8 columns), the matrices from it or from a half copy at the same
    /// offsets. The edge passes are dispatched from the GPU's edge count (`neuralEdgeArgs`): nothing is read back.
    package final class Network {
        let pack: GNNWeightPack
        let precision: Precision
        /// float: the pack and the padded layers; `matrices`: the same, or each value in half at the same index.
        let weights: MTLBuffer, matrices: MTLBuffer
        let width: Int
        /// Padded copies (offsets in values): the encoders' first layers, [48][W] and [24][W]; the decoder's last, [W][8].
        let nodeFirst: UInt32, edgeFirst: UInt32, decoderLast: UInt32
        /// Node latents (in `precision`): h, the next edge update's node parts p ([B][2W]); the output ([B][6], float,
        /// normalised: the network's own).
        let h: MTLBuffer, p: MTLBuffer, out: MTLBuffer
        /// Edge latents ([maxEdges][W], in `precision`).
        let e: MTLBuffer
        /// The edge passes' indirect arguments: groups of 8 rows, of 16, of 32.
        let args: MTLBuffer
        /// Every pass's NeuralOp, in encoding order: made on the first encode (the same every step), bound by offset, so
        /// nothing goes through the frame's constants.
        let ops: MTLBuffer
        var opList: [GPUNeuralOp] = []
        var opsReady = false

        init(device: MTLDevice, pack: GNNWeightPack, precision: Precision, bodies B: Int, maxEdges: Int) throws {
            precondition(pack.element == .float32, "the GPU network is made from float32 weights")
            precondition(pack.width == 128, "NeuralStep.metal's NEURAL_WIDTH")
            self.pack = pack
            self.precision = precision
            width = pack.width
            func buffer(_ length: Int, _ label: String) throws -> MTLBuffer {
                guard let b = device.makeBuffer(length: max(length, 256), options: .storageModeShared) else {
                    throw RendererError.resourceCreation("buffer \(label)")
                }
                b.label = label
                return b
            }
            let W = pack.width
            // The pack, then the padded layers.
            func rowsPadded(_ name: String, rows: Int) -> [Float] {
                let e = pack.entry(name), values = pack.floats(name)
                precondition(e.columns == W && e.rows <= rows)
                return values + [Float](repeating: 0, count: (rows - e.rows) * W)
            }
            let node = rowsPadded("nodeEncoder.first.weight", rows: NeuralGPUStepper.nodeStride)
            let edge = rowsPadded("edgeEncoder.first.weight", rows: NeuralGPUStepper.edgeStride)
            let lastEntry = pack.entry("decoderOut.weight"), lastValues = pack.floats("decoderOut.weight")
            precondition(lastEntry.rows == W && lastEntry.columns <= 8)
            var last = [Float](repeating: 0, count: W * 8)
            for i in 0..<W { for o in 0..<lastEntry.columns { last[i * 8 + o] = lastValues[i * lastEntry.columns + o] } }
            let base = pack.bytes.count / 4
            nodeFirst = UInt32(base)
            edgeFirst = UInt32(base + node.count)
            decoderLast = UInt32(base + node.count + edge.count)
            let extra = node + edge + last
            var all = [Float](repeating: 0, count: base + extra.count)
            all.withUnsafeMutableBytes { raw in
                pack.bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
            for (k, v) in extra.enumerated() { all[base + k] = v }
            let floats = try buffer(all.count * 4, "neuralWeights")
            all.withUnsafeBytes { floats.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            weights = floats
            if precision == .float16 {
                let halves = all.map { Float16($0) }
                let m = try buffer(halves.count * 2, "neuralWeightsHalf")
                halves.withUnsafeBytes { m.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                matrices = m
            } else {
                matrices = floats
            }
            let s = precision.size
            h = try buffer(B * W * s, "neuralH")
            p = try buffer(B * 2 * W * s, "neuralP")
            out = try buffer(B * FeatureLayout.target * 4, "neuralOut")
            e = try buffer(maxEdges * W * s, "neuralE")
            args = try buffer(9 * 4, "neuralNetworkArgs")
            ops = try buffer(128 * MemoryLayout<GPUNeuralOp>.stride, "neuralOps")
        }

        /// An entry's offset in values.
        func at(_ name: String) -> UInt32 { UInt32(pack.entry(name).offset / 4) }
    }

    /// The forward over the step's graph (`encodeGraph`'s buffers) into `network.out`.
    func encodeNetwork(_ enc: ComputePass, pipelines: Pipelines, _ net: Network, concurrent: Bool) {
        let B = count, W = net.width, rowsFrom = UInt32(B)   // (the edge count: edgeStarts[B])
        func barrier() { if concurrent { enc.memoryBarrier(scope: .buffers) } }
        var nextOp = 0
        /// Binds pass `op` (its slot in `net.ops`, filled on the first encode) at index 0.
        func bind(_ op: GPUNeuralOp) {
            if !net.opsReady { net.opList.append(op) }
            precondition(nextOp < 128, "neuralOps holds 128 passes")
            enc.setBuffer(net.ops, offset: nextOp * MemoryLayout<GPUNeuralOp>.stride, index: 0)
            nextOp += 1
        }
        // (The fused blocks: 256 threads a group, 8 rows a group up to 1024 bodies (a step's latency), above that 16 in
        // float, 32 in half (each group reads the weights again; half's rows take half the threadgroup memory): M4 Max,
        // float32, the network alone, 0.34 / 0.60 ms at 198 / 990 bodies with 8 against 0.48 / 0.63 with 16, and
        // 1.51 / 5.09 at 4158 / 16434 with 16 against 1.70 / 6.02; float16 at 16434, 4.61 with 32 against 5.04 with 16.)
        let half = net.precision == .float16, small = B <= 1024, rowsPer = small ? 8 : half ? 32 : 16
        let block = MTLSize(width: 256, height: 1, depth: 1), nodeGroups = MTLSize(width: (B + rowsPer - 1) / rowsPer, height: 1, depth: 1)
        let edgeKernel: Kernel = half ? (small ? .neuralEdgeBlockHalf8 : .neuralEdgeBlockHalf16) : (small ? .neuralEdgeBlock8 : .neuralEdgeBlock16)
        let nodeKernel: Kernel = half ? (small ? .neuralNodeBlockHalf8 : .neuralNodeBlockHalf16) : (small ? .neuralNodeBlock8 : .neuralNodeBlock16)
        let decoderKernel: Kernel = half ? (small ? .neuralDecoderHalf8 : .neuralDecoderHalf16) : (small ? .neuralDecoder8 : .neuralDecoder16)

        /// A block's ops: W1 (or its padded copy), b1, W2, b2, the norm, W_sr.
        func blockOp(rows: UInt32, k: Int, stride: Int, flags: UInt32, first: UInt32, _ name: String, project: String? = nil) -> GPUNeuralOp {
            GPUNeuralOp(dims: SIMD4(rows, UInt32(k), UInt32(W), flags),
                        at: SIMD4(UInt32(stride), first, net.at(name + ".first.bias"), net.at(name + ".second.weight")),
                        more: SIMD4(net.pack.eps, 0, 0, 0),
                        at2: SIMD4(net.at(name + ".second.bias"), net.at(name + ".norm.weight"), net.at(name + ".norm.bias"),
                                   project.map { net.at($0 + ".edgeSR.weight") } ?? 0))
        }
        func edgeBlock(_ op: GPUNeuralOp) {
            enc.setComputePipelineState(pipelines[edgeKernel])
            bind(op)
            enc.setBuffer(edges, offset: 0, index: 1)
            enc.setBuffer(net.weights, offset: 0, index: 2)
            enc.setBuffer(net.e, offset: 0, index: 3)
            enc.setBuffer(edgeStarts, offset: 0, index: 4)
            enc.setBuffer(net.p, offset: 0, index: 5)
            enc.setBuffer(senders, offset: 0, index: 6)
            enc.setBuffer(receivers, offset: 0, index: 7)
            enc.setBuffer(net.matrices, offset: 0, index: 8)
            barrier()
            enc.dispatchThreadgroups(indirectBuffer: net.args, indirectBufferOffset: small ? 0 : half ? 24 : 12, threadsPerThreadgroup: block)
        }
        func nodeBlock(_ op: GPUNeuralOp) {
            enc.setComputePipelineState(pipelines[nodeKernel])
            bind(op)
            enc.setBuffer(nodes, offset: 0, index: 1)
            enc.setBuffer(net.weights, offset: 0, index: 2)
            enc.setBuffer(net.h, offset: 0, index: 3)
            enc.setBuffer(net.e, offset: 0, index: 4)
            enc.setBuffer(incomingStarts, offset: 0, index: 5)
            enc.setBuffer(incoming, offset: 0, index: 6)
            enc.setBuffer(net.p, offset: 0, index: 7)
            enc.setBuffer(net.matrices, offset: 0, index: 8)
            barrier()
            enc.dispatchThreadgroups(nodeGroups, threadsPerThreadgroup: block)
        }

        // The edge passes' arguments.
        enc.setComputePipelineState(pipelines[.neuralEdgeArgs])
        enc.setBuffer(edgeStarts, offset: 0, index: 0)
        enc.setBuffer(params, offset: 0, index: 1)   // (counts.x: the bodies)
        enc.setBuffer(net.args, offset: 0, index: 2)
        barrier()
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        // The encoders: h (and the first round's p), e.
        let rounds = net.pack.rounds
        nodeBlock(blockOp(rows: UInt32(B), k: NeuralGPUStepper.nodeStride, stride: NeuralGPUStepper.nodeStride,
                          flags: GPUNeuralOp.encoder | (rounds > 0 ? GPUNeuralOp.project : 0), first: net.nodeFirst, "nodeEncoder",
                          project: rounds > 0 ? "rounds.0" : nil))
        edgeBlock(blockOp(rows: rowsFrom, k: NeuralGPUStepper.edgeStride, stride: NeuralGPUStepper.edgeStride,
                          flags: GPUNeuralOp.rowsFrom | GPUNeuralOp.encoder, first: net.edgeFirst, "edgeEncoder"))

        // The rounds: the edges from both ends, then the nodes from their incoming edges (and the next round's p).
        for r in 0..<rounds {
            let at = "rounds.\(r)."
            edgeBlock(GPUNeuralOp(dims: SIMD4(rowsFrom, UInt32(W), UInt32(W), GPUNeuralOp.rowsFrom | GPUNeuralOp.gather | GPUNeuralOp.residual),
                                  at: SIMD4(UInt32(W), net.at(at + "edgeE.weight"), net.at(at + "edgeE.bias"), net.at(at + "edgeSecond.weight")),
                                  more: SIMD4(net.pack.eps, 0, 0, 0),
                                  at2: SIMD4(net.at(at + "edgeSecond.bias"), net.at(at + "edgeNorm.weight"), net.at(at + "edgeNorm.bias"), 0)))
            let next = r + 1 < rounds ? "rounds.\(r + 1)" : nil
            nodeBlock(blockOp(rows: UInt32(B), k: 2 * W, stride: W, flags: GPUNeuralOp.residual | (next != nil ? GPUNeuralOp.project : 0),
                              first: net.at(at + "node.first.weight"), at + "node", project: next))
        }

        // The decoder.
        enc.setComputePipelineState(pipelines[decoderKernel])
        bind(GPUNeuralOp(dims: SIMD4(UInt32(B), UInt32(W), UInt32(FeatureLayout.target), 0),
                         at: SIMD4(0, net.at("decoderHidden.weight"), net.at("decoderHidden.bias"), net.decoderLast),
                         at2: SIMD4(net.at("decoderOut.bias"), 0, 0, 0)))
        enc.setBuffer(net.h, offset: 0, index: 1)
        enc.setBuffer(net.weights, offset: 0, index: 2)
        enc.setBuffer(net.out, offset: 0, index: 3)
        enc.setBuffer(net.matrices, offset: 0, index: 8)
        barrier()
        enc.dispatchThreadgroups(nodeGroups, threadsPerThreadgroup: block)
        // (The passes, once: written before this command buffer is committed, read by its dispatches.)
        if !net.opsReady {
            net.opList.withUnsafeBytes { net.ops.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            net.opsReady = true
        }
    }

    /// The moving bodies stepped by the network's output, then the held one pulled (Rollout.moveBodies, hold).
    func encodeMoves(_ enc: ComputePass, pipelines: Pipelines, _ net: Network, _ b: PhysicsGPU.StepBuffers) {
        enc.setComputePipelineState(pipelines[.neuralMove])
        enc.setBuffer(params, offset: 0, index: 0)
        enc.setBuffer(b.bodies, offset: 0, index: 1)
        enc.setBuffer(history, offset: 0, index: 2)
        enc.setBuffer(constants, offset: 0, index: 9)
        enc.setBuffer(scale, offset: 0, index: 10)
        enc.setBuffer(moving, offset: 0, index: 17)
        enc.setBuffer(net.out, offset: 0, index: 19)
        enc.setBuffer(failureCount, offset: 0, index: 20)
        dispatch(enc, pipelines[.neuralMove], count, b)
        enc.setComputePipelineState(pipelines[.neuralHold])
        enc.setBuffer(b.grab, offset: 0, index: 15)
        dispatch(enc, pipelines[.neuralHold], 1, b)
    }

    // MARK: Tests

    /// Puts a graph the CPU wrote (`GraphWriter.batch`, scaled, one graph) in place of the step's (nodes, edges,
    /// senders, receivers, their count, the incoming lists), for the network alone.
    package func loadGraph(_ g: GraphBatch) {
        precondition(g.nodeCount == count && g.normalised && g.edgeCount <= maxEdges)
        let N = count, E = g.edgeCount
        let n = nodes.contents().bindMemory(to: Float.self, capacity: N * NeuralGPUStepper.nodeStride)
        for i in 0..<N {
            for k in 0..<NeuralGPUStepper.nodeStride { n[i * NeuralGPUStepper.nodeStride + k] = k < FeatureLayout.node ? g.nodes[i * FeatureLayout.node + k] : 0 }
        }
        let x = edges.contents().bindMemory(to: Float.self, capacity: max(E, 1) * NeuralGPUStepper.edgeStride)
        for j in 0..<E {
            for k in 0..<NeuralGPUStepper.edgeStride { x[j * NeuralGPUStepper.edgeStride + k] = k < FeatureLayout.edge ? g.edges[j * FeatureLayout.edge + k] : 0 }
        }
        let s = senders.contents().bindMemory(to: UInt32.self, capacity: max(E, 1)), r = receivers.contents().bindMemory(to: UInt32.self, capacity: max(E, 1))
        for j in 0..<E { s[j] = UInt32(g.senders[j]); r[j] = UInt32(g.receivers[j]) }
        edgeStarts.contents().bindMemory(to: UInt32.self, capacity: N + 1)[N] = UInt32(E)
        let (lists, width) = GraphTensors.incomingLists(receivers: g.receivers, nodeCount: N, edgeCount: E)
        let starts = incomingStarts.contents().bindMemory(to: UInt32.self, capacity: N + 1)
        let list = incoming.contents().bindMemory(to: UInt32.self, capacity: max(E, 1))
        var at = 0
        for i in 0..<N {
            starts[i] = UInt32(at)
            for k in 0..<width where lists[i * width + k] < Int32(E) {
                list[at] = UInt32(lists[i * width + k])
                at += 1
            }
        }
        starts[N] = UInt32(at)
    }

    /// The network alone over the graph in place (`loadGraph`'s, or the last step's).
    package func encodeNetworkOnly(_ enc: ComputePass, pipelines: Pipelines) {
        guard let network else { preconditionFailure("a stepper made without weights") }
        encodeNetwork(enc, pipelines: pipelines, network, concurrent: false)
    }

    /// The network's output ([B][6], normalised), once the work that wrote it is done.
    package func readOutput() -> [Float] {
        guard let network else { return [] }
        let n = count * FeatureLayout.target
        return Array(UnsafeBufferPointer(start: network.out.contents().bindMemory(to: Float.self, capacity: max(n, 1)), count: n))
    }
}
