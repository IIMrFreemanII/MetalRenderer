import Foundation
import Metal
import EngineCore
import Physics
import NeuralPhysics

/// The neural pile's step on the GPU (.claude/plans/neural-gpu-step.md): what NeuralStepper does on the CPU, as a
/// GPU stepper (Physics' `GPURigidBodyStepper`), so the whole step runs in the frame's command buffer.
///
/// Built so far: the graph and the network (Shaders/NeuralStep.metal). Each step: the velocity history and the step's
/// poses (`neuralAdvance`, as `Rollout.Track.advance` and `capture`), the edges in the CPU's order (`neuralCountEdges`,
/// `neuralScan`, `neuralWriteEdges`), the nodes (`neuralWriteNodes`), each node's incoming edges (`neuralIncoming*`),
/// all scaled by the network's normaliser as `GraphWriter` writes them; then, with weights, the contact GNN's forward
/// into `network.out` (`Network`, NeuralGPUStepper+Network.swift). The moves are the plan's step 5: until then
/// `encodeStep` moves nothing.
package final class NeuralGPUStepper: GPURigidBodyStepper {
    package let count: Int
    /// The most edges a step can have: every body's pair entries, two edges each.
    package let maxEdges: Int
    /// [3][B][6]: u, ω at t - 2, t - 1, t (raw: m/s, rad/s).
    let history: MTLBuffer
    /// Per body the step's position (w 0) and rotation (the window's row t).
    let poses: MTLBuffer
    /// Per body its velocity and angular velocity before the step's commands.
    let before: MTLBuffer
    let constants: MTLBuffer
    /// Node means, node 1/std, edge means, edge 1/std (MSL NEURAL_SCALE_*).
    let scale: MTLBuffer
    let edgeCounts: MTLBuffer, edgeStarts: MTLBuffer, entryEdge: MTLBuffer
    /// [maxEdges][20] scaled (19 used), their senders and receivers.
    let edges: MTLBuffer, senders: MTLBuffer, receivers: MTLBuffer
    /// The incoming lists: per node a count and a start (B + 1, the last the total), then the edges.
    let incomingCounts: MTLBuffer, incomingStarts: MTLBuffer, incoming: MTLBuffer
    /// [B][44] scaled (41 used), and per body 1 where it moves.
    let nodes: MTLBuffer, moving: MTLBuffer
    /// The scans' indirect arguments (threadgroups of 64 over the edges): edges, incoming.
    let edgeArgs: MTLBuffer, incomingArgs: MTLBuffer
    /// The network's weights and latents (nil: the graph alone).
    package let network: Network?
    /// Whether a step ran since the start: the first takes the bodies' velocities as its history.
    private var started = false
    /// Whether this step's commands ran (`encodeCommandsWillRun`), for its kicks.
    private var kicked = false

    static let nodeStride = 44, edgeStride = 20

    /// For a world of `constants.count` bodies (`BodyConstants.of`), its features scaled by `normaliser`; with `weights`
    /// (the network's, float32), its forward too.
    package init(device: MTLDevice, normaliser: Normaliser, constants c: [BodyConstants], weights: GNNWeightPack? = nil) throws {
        let B = c.count
        count = B
        maxEdges = 2 * PhysicsWorld.maxPairs * max(B, 1)
        func buffer(_ length: Int, _ label: String) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: max(length, 256), options: .storageModeShared) else {
                throw RendererError.resourceCreation("buffer \(label)")
            }
            b.label = label
            return b
        }
        history = try buffer(3 * B * 6 * 4, "neuralHistory")
        poses = try buffer(B * 32, "neuralPoses")
        before = try buffer(B * 32, "neuralBefore")
        constants = try buffer(B * MemoryLayout<GPUNeuralBody>.stride, "neuralConstants")
        scale = try buffer(128 * 4, "neuralScale")
        edgeCounts = try buffer(B * 4, "neuralEdgeCounts")
        edgeStarts = try buffer((B + 1) * 4, "neuralEdgeStarts")
        entryEdge = try buffer(B * PhysicsWorld.maxPairs * 4, "neuralEntryEdge")
        edges = try buffer(maxEdges * NeuralGPUStepper.edgeStride * 4, "neuralEdges")
        senders = try buffer(maxEdges * 4, "neuralSenders")
        receivers = try buffer(maxEdges * 4, "neuralReceivers")
        incomingCounts = try buffer(B * 4, "neuralIncomingCounts")
        incomingStarts = try buffer((B + 1) * 4, "neuralIncomingStarts")
        incoming = try buffer(maxEdges * 4, "neuralIncoming")
        nodes = try buffer(B * NeuralGPUStepper.nodeStride * 4, "neuralNodes")
        moving = try buffer(B * 4, "neuralMoving")
        edgeArgs = try buffer(12, "neuralEdgeArgs")
        incomingArgs = try buffer(12, "neuralIncomingArgs")
        let most = maxEdges
        network = try weights.map { try Network(device: device, pack: $0, bodies: B, maxEdges: most) }

        let bodies = constants.contents().bindMemory(to: GPUNeuralBody.self, capacity: max(B, 1))
        for i in 0..<B {
            let k = c[i]
            bodies[i] = GPUNeuralBody(kind: SIMD4(k.kind, k.radius), extents: SIMD4(k.extents, k.logMass),
                                      moments: SIMD4(k.logMoments, k.friction),
                                      more: SIMD4(k.restitution, FeatureBuilder.spinRadius(k), 0, 0))
        }
        // (1 / std as GraphWriter.Scale finds it, in Swift: the same bits.)
        var s = [Float](repeating: 0, count: 128)
        for k in 0..<FeatureLayout.node {
            s[k] = normaliser.nodeMean[k]
            s[44 + k] = 1 / normaliser.nodeStd[k]
        }
        for k in 0..<FeatureLayout.edge {
            s[88 + k] = normaliser.edgeMean[k]
            s[108 + k] = 1 / normaliser.edgeStd[k]
        }
        s.withUnsafeBytes { scale.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    // MARK: GPURigidBodyStepper

    package func encodeCommandsWillRun(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {
        var p = params(b)
        enc.setComputePipelineState(pipelines[.neuralBeforeCommands])
        enc.setBytes(&p, length: MemoryLayout<GPUNeuralParams>.stride, index: 0)
        enc.setBuffer(b.bodies, offset: 0, index: 1)
        enc.setBuffer(before, offset: 0, index: 2)
        dispatch(enc, pipelines[.neuralBeforeCommands], count, b)
        kicked = true
    }

    package func encodeStep(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {
        encodeGraph(enc, pipelines: pipelines, b)
        if let network { encodeNetwork(enc, pipelines: pipelines, network, concurrent: b.concurrent) }
    }

    package func encodeReset(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {
        started = false
        kicked = false
    }

    // MARK: The graph

    private func params(_ b: PhysicsGPU.StepBuffers) -> GPUNeuralParams {
        GPUNeuralParams(counts: SIMD4(UInt32(count), started ? 1 : 0, kicked ? 1 : 0, 0),
                        step: SIMD4(PhysicsWorld.stepLength, 1 / Float(PhysicsWorld.maxContacts), 0, 0))
    }

    private func dispatch(_ enc: ComputePass, _ state: MTLComputePipelineState, _ threads: Int, _ b: PhysicsGPU.StepBuffers) {
        if b.concurrent { enc.memoryBarrier(scope: .buffers) }
        let width = min(state.threadExecutionWidth, max(threads, 1))
        enc.dispatchThreads(MTLSize(width: max(threads, 1), height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }

    private func scan(_ enc: ComputePass, pipelines: Pipelines, _ counts: MTLBuffer, into starts: MTLBuffer, args: MTLBuffer,
                      _ b: PhysicsGPU.StepBuffers) {
        var n = UInt32(count)
        let kernel = pipelines[.neuralScan]
        enc.setComputePipelineState(kernel)
        enc.setBuffer(counts, offset: 0, index: 0)
        enc.setBuffer(starts, offset: 0, index: 1)
        enc.setBytes(&n, length: 4, index: 2)
        enc.setBuffer(args, offset: 0, index: 3)
        if b.concurrent { enc.memoryBarrier(scope: .buffers) }
        enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))
    }

    /// The step's graph from the world as the physics step leaves it, into `nodes`, `edges`, `senders`, `receivers`,
    /// `moving` and the incoming lists; the edges' count at `edgeStarts[count]`.
    package func encodeGraph(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {
        var p = params(b)
        started = true
        kicked = false
        let bind = { (k: Kernel) in
            enc.setComputePipelineState(pipelines[k])
            enc.setBytes(&p, length: MemoryLayout<GPUNeuralParams>.stride, index: 0)
            enc.setBuffer(b.bodies, offset: 0, index: 1)
            enc.setBuffer(self.history, offset: 0, index: 2)
            enc.setBuffer(self.poses, offset: 0, index: 3)
        }
        bind(.neuralAdvance)
        enc.setBuffer(before, offset: 0, index: 4)
        dispatch(enc, pipelines[.neuralAdvance], count, b)

        bind(.neuralCountEdges)
        enc.setBuffer(b.pairs, offset: 0, index: 5)
        enc.setBuffer(b.pairCounts, offset: 0, index: 6)
        enc.setBuffer(edgeCounts, offset: 0, index: 7)
        dispatch(enc, pipelines[.neuralCountEdges], count, b)
        scan(enc, pipelines: pipelines, edgeCounts, into: edgeStarts, args: edgeArgs, b)

        bind(.neuralWriteEdges)
        enc.setBuffer(b.statics, offset: 0, index: 4)
        enc.setBuffer(b.pairs, offset: 0, index: 5)
        enc.setBuffer(b.pairCounts, offset: 0, index: 6)
        enc.setBuffer(edgeStarts, offset: 0, index: 7)
        enc.setBuffer(b.contacts, offset: 0, index: 8)
        enc.setBuffer(constants, offset: 0, index: 9)
        enc.setBuffer(scale, offset: 0, index: 10)
        enc.setBuffer(edges, offset: 0, index: 11)
        enc.setBuffer(senders, offset: 0, index: 12)
        enc.setBuffer(receivers, offset: 0, index: 13)
        enc.setBuffer(entryEdge, offset: 0, index: 14)
        dispatch(enc, pipelines[.neuralWriteEdges], count, b)

        bind(.neuralWriteNodes)
        enc.setBuffer(constants, offset: 0, index: 9)
        enc.setBuffer(scale, offset: 0, index: 10)
        enc.setBuffer(b.grab, offset: 0, index: 15)
        enc.setBuffer(nodes, offset: 0, index: 16)
        enc.setBuffer(moving, offset: 0, index: 17)
        dispatch(enc, pipelines[.neuralWriteNodes], count, b)

        bind(.neuralIncomingCount)
        enc.setBuffer(b.pairs, offset: 0, index: 5)
        enc.setBuffer(b.pairCounts, offset: 0, index: 6)
        enc.setBuffer(incomingCounts, offset: 0, index: 7)
        dispatch(enc, pipelines[.neuralIncomingCount], count, b)
        scan(enc, pipelines: pipelines, incomingCounts, into: incomingStarts, args: incomingArgs, b)

        bind(.neuralIncomingWrite)
        enc.setBuffer(b.pairs, offset: 0, index: 5)
        enc.setBuffer(b.pairCounts, offset: 0, index: 6)
        enc.setBuffer(incomingStarts, offset: 0, index: 7)
        enc.setBuffer(entryEdge, offset: 0, index: 14)
        enc.setBuffer(incoming, offset: 0, index: 18)
        dispatch(enc, pipelines[.neuralIncomingWrite], count, b)
    }

    // MARK: Reading back (tests; the work that wrote them must be done)

    package struct Graph {
        package var edgeCount: Int
        /// [B][41], [E][19] scaled, as GraphWriter writes them.
        package var nodes: [Float], edges: [Float]
        package var senders: [Int32], receivers: [Int32]
        package var moving: [Float]
        /// Per node its incoming edges, ascending.
        package var incoming: [[Int32]]
    }

    package func readGraph() -> Graph {
        func read<T>(_ b: MTLBuffer, _ n: Int, _ t: T.Type) -> [T] {
            Array(UnsafeBufferPointer(start: b.contents().bindMemory(to: T.self, capacity: max(n, 1)), count: n))
        }
        let B = count, starts = read(incomingStarts, B + 1, UInt32.self)
        let E = Int(read(edgeStarts, B + 1, UInt32.self)[B])
        let rawNodes = read(nodes, B * NeuralGPUStepper.nodeStride, Float.self), rawEdges = read(edges, E * NeuralGPUStepper.edgeStride, Float.self)
        let all = read(incoming, Int(starts[B]), UInt32.self)
        return Graph(edgeCount: E,
                     nodes: (0..<B).flatMap { i in rawNodes[(i * NeuralGPUStepper.nodeStride)..<(i * NeuralGPUStepper.nodeStride + FeatureLayout.node)] },
                     edges: (0..<E).flatMap { e in rawEdges[(e * NeuralGPUStepper.edgeStride)..<(e * NeuralGPUStepper.edgeStride + FeatureLayout.edge)] },
                     senders: read(senders, E, UInt32.self).map { Int32($0) }, receivers: read(receivers, E, UInt32.self).map { Int32($0) },
                     moving: read(moving, B, Float.self),
                     incoming: (0..<B).map { r in all[Int(starts[r])..<Int(starts[r + 1])].map { Int32($0) } })
    }
}
