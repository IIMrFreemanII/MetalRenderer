import Foundation
import Metal
import EngineCore
import Physics
import NeuralPhysics

extension NeuralGPUStepper {
    /// The contact GNN's forward on the GPU (Shaders/NeuralStep.metal's network part): GNNInference's passes as engine
    /// kernels, its weights in one buffer (`GNNWeightPack`, float32), its latents sized for the world. The edge passes
    /// are dispatched from the GPU's edge count (`neuralEdgeArgs`), so nothing is read back.
    package final class Network {
        let pack: GNNWeightPack
        let weights: MTLBuffer
        let width: Int
        /// Node latents: h, the edge update's node parts p ([B][2W]), the node update's input hs ([B][2W]), u, v
        /// (scratch), the output ([B][6], normalised: the network's own).
        let h: MTLBuffer, p: MTLBuffer, hs: MTLBuffer, u: MTLBuffer, v: MTLBuffer, out: MTLBuffer
        /// Edge latents ([maxEdges][W]): e, a (the edge update's first layer, then its ReLU), m (its second).
        let e: MTLBuffer, a: MTLBuffer, m: MTLBuffer
        /// The edge passes' indirect arguments: GEMM tiles, then row groups.
        let args: MTLBuffer
        /// Every pass's NeuralOp, in encoding order: made on the first encode (the same every step), bound by offset, so
        /// nothing goes through the frame's constants.
        let ops: MTLBuffer
        var opList: [GPUNeuralOp] = []
        var opsReady = false

        init(device: MTLDevice, pack: GNNWeightPack, bodies B: Int, maxEdges: Int) throws {
            precondition(pack.element == .float32, "the GPU network takes float32 weights (so far)")
            precondition(pack.width == 128, "NeuralStep.metal's NEURAL_WIDTH")
            self.pack = pack
            width = pack.width
            func buffer(_ length: Int, _ label: String) throws -> MTLBuffer {
                guard let b = device.makeBuffer(length: max(length, 256), options: .storageModeShared) else {
                    throw RendererError.resourceCreation("buffer \(label)")
                }
                b.label = label
                return b
            }
            let packed = try buffer(pack.bytes.count, "neuralWeights")
            pack.bytes.withUnsafeBytes { packed.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            weights = packed
            let W = pack.width
            h = try buffer(B * W * 4, "neuralH")
            p = try buffer(B * 2 * W * 4, "neuralP")
            hs = try buffer(B * 2 * W * 4, "neuralHS")
            u = try buffer(B * W * 4, "neuralU")
            v = try buffer(B * W * 4, "neuralV")
            out = try buffer(B * FeatureLayout.target * 4, "neuralOut")
            e = try buffer(maxEdges * W * 4, "neuralE")
            a = try buffer(maxEdges * W * 4, "neuralA")
            m = try buffer(maxEdges * W * 4, "neuralM")
            args = try buffer(6 * 4, "neuralNetworkArgs")
            ops = try buffer(128 * MemoryLayout<GPUNeuralOp>.stride, "neuralOps")
        }

        /// An entry's offset in floats.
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

        /// y = act(x · W + b) over `rows` node rows, or over the edges.
        func gemm(_ x: MTLBuffer, stride xs: Int, edges onEdges: Bool, in k: Int, out c: Int, _ layer: String, bias: Bool = true,
                  relu: Bool = false, into y: MTLBuffer, stride ys: Int) {
            var flags: UInt32 = 0
            if bias { flags |= GPUNeuralOp.bias }
            if relu { flags |= GPUNeuralOp.relu }
            if onEdges { flags |= GPUNeuralOp.rowsFrom }
            let op = GPUNeuralOp(dims: SIMD4(onEdges ? rowsFrom : UInt32(B), UInt32(k), UInt32(c), flags),
                                 at: SIMD4(UInt32(xs), UInt32(ys), net.at(layer + ".weight"), bias ? net.at(layer + ".bias") : 0))
            enc.setComputePipelineState(pipelines[.neuralGemm])
            bind(op)
            enc.setBuffer(x, offset: 0, index: 1)
            enc.setBuffer(net.weights, offset: 0, index: 2)
            enc.setBuffer(y, offset: 0, index: 3)
            enc.setBuffer(edgeStarts, offset: 0, index: 4)
            barrier()
            let group = MTLSize(width: 128, height: 1, depth: 1)
            if onEdges {
                precondition(c == W, "neuralEdgeArgs' column tiles are W's")
                enc.dispatchThreadgroups(indirectBuffer: net.args, indirectBufferOffset: 0, threadsPerThreadgroup: group)
            } else {
                enc.dispatchThreadgroups(MTLSize(width: (B + 31) / 32, height: (c + 31) / 32, depth: 1), threadsPerThreadgroup: group)
            }
        }
        /// out = (residual ? x : 0) + LayerNorm(m), a row each (out may be x).
        func norm(_ x: MTLBuffer, _ m: MTLBuffer, _ layer: String, residual: Bool, edges onEdges: Bool, into out: MTLBuffer) {
            var flags: UInt32 = residual ? GPUNeuralOp.residual : 0
            if onEdges { flags |= GPUNeuralOp.rowsFrom }
            let op = GPUNeuralOp(dims: SIMD4(onEdges ? rowsFrom : UInt32(B), UInt32(W), UInt32(W), flags),
                                 at: SIMD4(UInt32(W), UInt32(W), net.at(layer + ".weight"), net.at(layer + ".bias")),
                                 more: SIMD4(net.pack.eps, 0, 0, 0))
            enc.setComputePipelineState(pipelines[.neuralNorm])
            bind(op)
            enc.setBuffer(x, offset: 0, index: 1)
            enc.setBuffer(net.weights, offset: 0, index: 2)
            enc.setBuffer(out, offset: 0, index: 3)
            enc.setBuffer(edgeStarts, offset: 0, index: 4)
            enc.setBuffer(m, offset: 0, index: 5)
            rowGroups(onEdges)
        }
        func rowGroups(_ onEdges: Bool) {
            barrier()
            let group = MTLSize(width: 256, height: 1, depth: 1)
            if onEdges {
                enc.dispatchThreadgroups(indirectBuffer: net.args, indirectBufferOffset: 12, threadsPerThreadgroup: group)
            } else {
                enc.dispatchThreadgroups(MTLSize(width: (B + 7) / 8, height: 1, depth: 1), threadsPerThreadgroup: group)
            }
        }

        // The edge passes' arguments.
        enc.setComputePipelineState(pipelines[.neuralEdgeArgs])
        enc.setBuffer(edgeStarts, offset: 0, index: 0)
        enc.setBuffer(params, offset: 0, index: 1)   // (counts.x: the bodies)
        enc.setBuffer(net.args, offset: 0, index: 2)
        barrier()
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        // The encoders.
        gemm(nodes, stride: NeuralGPUStepper.nodeStride, edges: false, in: FeatureLayout.node, out: W, "nodeEncoder.first", relu: true,
             into: net.u, stride: W)
        gemm(net.u, stride: W, edges: false, in: W, out: W, "nodeEncoder.second", into: net.v, stride: W)
        norm(net.v, net.v, "nodeEncoder.norm", residual: false, edges: false, into: net.h)
        gemm(edges, stride: NeuralGPUStepper.edgeStride, edges: true, in: FeatureLayout.edge, out: W, "edgeEncoder.first", relu: true,
             into: net.a, stride: W)
        gemm(net.a, stride: W, edges: true, in: W, out: W, "edgeEncoder.second", into: net.m, stride: W)
        norm(net.m, net.m, "edgeEncoder.norm", residual: false, edges: true, into: net.e)

        // The rounds.
        for r in 0..<net.pack.rounds {
            let at = "rounds.\(r)."
            gemm(net.h, stride: W, edges: false, in: W, out: 2 * W, at + "edgeSR", bias: false, into: net.p, stride: 2 * W)
            gemm(net.e, stride: W, edges: true, in: W, out: W, at + "edgeE", into: net.a, stride: W)
            enc.setComputePipelineState(pipelines[.neuralEdgePre])
            bind(GPUNeuralOp(dims: SIMD4(rowsFrom, UInt32(W), UInt32(W), GPUNeuralOp.rowsFrom)))
            enc.setBuffer(net.a, offset: 0, index: 1)
            enc.setBuffer(net.p, offset: 0, index: 2)
            enc.setBuffer(senders, offset: 0, index: 3)
            enc.setBuffer(edgeStarts, offset: 0, index: 4)
            enc.setBuffer(receivers, offset: 0, index: 5)
            rowGroups(true)
            gemm(net.a, stride: W, edges: true, in: W, out: W, at + "edgeSecond", into: net.m, stride: W)
            norm(net.e, net.m, at + "edgeNorm", residual: true, edges: true, into: net.e)

            enc.setComputePipelineState(pipelines[.neuralNodeInput])
            bind(GPUNeuralOp(dims: SIMD4(UInt32(B), UInt32(W), UInt32(2 * W), 0)))
            enc.setBuffer(net.h, offset: 0, index: 1)
            enc.setBuffer(net.e, offset: 0, index: 2)
            enc.setBuffer(net.hs, offset: 0, index: 3)
            enc.setBuffer(incomingStarts, offset: 0, index: 4)
            enc.setBuffer(incoming, offset: 0, index: 5)
            barrier()
            enc.dispatchThreads(MTLSize(width: W, height: max(B, 1), depth: 1), threadsPerThreadgroup: MTLSize(width: W, height: 1, depth: 1))
            gemm(net.hs, stride: 2 * W, edges: false, in: 2 * W, out: W, at + "node.first", relu: true, into: net.u, stride: W)
            gemm(net.u, stride: W, edges: false, in: W, out: W, at + "node.second", into: net.v, stride: W)
            norm(net.h, net.v, at + "node.norm", residual: true, edges: false, into: net.h)
        }

        // The decoder.
        gemm(net.h, stride: W, edges: false, in: W, out: W, "decoderHidden", relu: true, into: net.u, stride: W)
        gemm(net.u, stride: W, edges: false, in: W, out: FeatureLayout.target, "decoderOut", into: net.out, stride: FeatureLayout.target)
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
