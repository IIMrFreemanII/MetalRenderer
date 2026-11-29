import XCTest
import Metal
import simd
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import NeuralPhysics
@testable import Physics

/// The neural GPU stepper (NeuralGPUStepper.swift, Shaders/NeuralStep.metal) against the CPU's: given the world's
/// bodies, pairs and contacts as a step's start leaves them, its graph is the one NeuralStepper writes
/// (`Rollout.Track.advance`, `capture`, `GraphWriter.batch` scaled): the same edges in the same order, the same
/// senders, receivers, who moves and incoming lists, the features within 2e-5 (scaled). Over steps with commands (the
/// history's kicks) and a held body.
final class NeuralGPUStepperTests: XCTestCase {
    private static var compiled: (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines)?

    private func metal() throws -> (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines) {
        if let compiled = NeuralGPUStepperTests.compiled { return compiled }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no Metal device") }
        let shaders = SourceTree.packageRoot.appendingPathComponent("Sources/MetalRenderer/Shaders.metal")
        let pipelines = try Pipelines(device: device, source: shaders, lightTypes: 0x3F, stats: false)
        NeuralGPUStepperTests.compiled = (device, queue, pipelines)
        return (device, queue, pipelines)
    }

    /// The solver as a stepper that, at each step's start, hands the world to `look` (with the bodies from before the
    /// step's commands, if it had any).
    private final class Watcher: RigidBodyStepper {
        var before: [GPUPhysicsBody]?
        let look: (PhysicsWorld, [GPUPhysicsBody]?) -> Void
        init(_ look: @escaping (PhysicsWorld, [GPUPhysicsBody]?) -> Void) { self.look = look }
        func commandsWillRun(_ world: PhysicsWorld) { before = world.bodies }
        func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams) {
            look(world, before)
            before = nil
            world.solveSubsteps(p)
        }
        func reset(_ world: PhysicsWorld) {}
    }

    /// A normaliser of distinct means and spreads (none 1: the scaling shows).
    private func normaliser() -> Normaliser {
        var state: UInt64 = 99
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24)
        }
        func row(_ n: Int, _ lo: Float, _ hi: Float) -> [Float] { (0..<n).map { _ in lo + (hi - lo) * next() } }
        return Normaliser(nodeMean: row(FeatureLayout.node, -0.5, 0.5), nodeStd: row(FeatureLayout.node, 0.2, 3),
                          edgeMean: row(FeatureLayout.edge, -0.5, 0.5), edgeStd: row(FeatureLayout.edge, 0.2, 3),
                          targetMean: row(FeatureLayout.target, -0.1, 0.1), targetStd: row(FeatureLayout.target, 0.5, 2))
    }

    private func buffer<T>(_ device: MTLDevice, _ a: [T], length: Int? = nil) -> MTLBuffer {
        let b = device.makeBuffer(length: max(length ?? a.count * MemoryLayout<T>.stride, 256), options: .storageModeShared)!
        a.withUnsafeBytes { if !$0.isEmpty { b.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
        return b
    }

    private func write<T>(_ a: [T], into b: MTLBuffer) {
        a.withUnsafeBytes { if !$0.isEmpty { b.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
    }

    private func check(seed: Int, far: Bool, steps: Int, grab: ClosedRange<Int>? = nil) throws {
        let m = try metal()
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = .solver
        settings.physics.backend = .cpu
        settings.physics.pileSeed = seed
        settings.physics.pileFar = far
        let scene = Scene(settings), world = scene.physics!
        var spec = PileScene.spec(seed: UInt64(seed), far: far)
        spec.grab = nil
        let shapes = world.bodies.indices.map { i in i < spec.bodies.count ? spec.bodies[i].shape : PileShape.sphere(radius: PileScene.shotBall.radius) }
        let constants = BodyConstants.of(shapes: shapes, world)
        let n = normaliser(), scale = GraphWriter.Scale(n)
        let gpu = try NeuralGPUStepper(device: m.device, normaliser: n, constants: constants)
        let B = world.bodies.count, k = PhysicsWorld.maxPairs
        let bodies = buffer(m.device, world.bodies), statics = buffer(m.device, world.statics)
        let pairs = buffer(m.device, [GPUPhysicsPair](), length: B * k * MemoryLayout<GPUPhysicsPair>.stride)
        let counts = buffer(m.device, [UInt32](repeating: 0, count: B))
        let contacts = buffer(m.device, [GPUPhysicsContact](), length: B * k * PhysicsWorld.maxContacts * MemoryLayout<GPUPhysicsContact>.stride)
        let grabBuffer = buffer(m.device, [GPUPhysicsGrab()]), unused = buffer(m.device, [UInt32](repeating: 0, count: 64))
        func stepBuffers(_ step: Int) -> PhysicsGPU.StepBuffers {
            PhysicsGPU.StepBuffers(params: unused, bodies: bodies, statics: statics, shapes: unused, samples: unused, sdfScene: unused,
                                   pairs: pairs, pairCounts: counts, contacts: contacts, start: unused, wake: unused, grab: grabBuffer,
                                   count: B, step: step, concurrent: false)
        }
        func run(_ encode: (ComputePass) -> Void) {
            let cmd = m.queue.makeCommandBuffer()!
            let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
            encode(Metal3Pass(enc: enc))
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
        }

        var track: Rollout.Track?
        var step = 0, kicked = 0, held = 0, edgesSeen = 0, worstNode: Float = 0, worstEdge: Float = 0
        let watcher = Watcher { w, before in
            // The CPU's: NeuralStepper.step's graph.
            if var t = track {
                t.advance(kicks: before)
                track = t
            } else {
                track = Rollout.Track(world: w, constants: constants)
            }
            track!.capture()
            let batch = GraphWriter.batch([track!.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil, scale: scale)
            let (lists, width) = GraphTensors.incomingLists(receivers: batch.receivers, nodeCount: batch.nodeCount, edgeCount: batch.edgeCount)

            // The GPU's, from the same world.
            let b = stepBuffers(step)
            if let before {
                self.write(before, into: bodies)
                run { gpu.encodeCommandsWillRun($0, pipelines: m.pipelines, b) }
                kicked += 1
            }
            self.write(w.bodies, into: bodies)
            self.write(w.pairs, into: pairs)
            self.write(w.pairCounts, into: counts)
            self.write(w.contacts, into: contacts)
            grabBuffer.contents().storeBytes(of: w.grab, as: GPUPhysicsGrab.self)
            if w.grab.target.w > 0 { held += 1 }
            run { gpu.encodeStep($0, pipelines: m.pipelines, b) }
            let g = gpu.readGraph()

            let at = "seed \(seed)\(far ? " far" : ""), step \(step)"
            XCTAssertEqual(g.edgeCount, batch.edgeCount, "\(at): edges")
            XCTAssertEqual(g.senders, batch.senders, "\(at): senders")
            XCTAssertEqual(g.receivers, batch.receivers, "\(at): receivers")
            XCTAssertEqual(g.moving, batch.moving, "\(at): who moves")
            for (x, y) in zip(g.nodes, batch.nodes) { worstNode = max(worstNode, abs(x - y)) }
            if g.edgeCount == batch.edgeCount {
                for (x, y) in zip(g.edges, batch.edges.prefix(batch.edgeCount * FeatureLayout.edge)) { worstEdge = max(worstEdge, abs(x - y)) }
            }
            for r in 0..<B {
                let want = lists[(r * width)..<((r + 1) * width)].filter { $0 < Int32(batch.edgeCount) }
                XCTAssertEqual(g.incoming[r], Array(want), "\(at): node \(r)'s incoming")
            }
            edgesSeen += batch.edgeCount
            step += 1
        }
        world.use(nil)
        world.use(watcher)
        for s in 0..<steps {
            if let grab, grab.contains(s) {
                let b = world.bodies[3]
                world.grab = GPUPhysicsGrab(target: SIMD4(PhysicsMath.xyz(b.position) + [0, 0.02, 0], 1), anchor: SIMD4(0.01, 0, 0, 0), body: 3)
            } else {
                world.grab = GPUPhysicsGrab()
            }
            world.step()
        }
        XCTAssertGreaterThan(edgesSeen, 0)
        // (Scaled: a raw difference times up to 5, 1 / the smallest spread here. Measured: 9.5e-6 at worst.)
        XCTAssertLessThan(worstNode, 2e-5, "nodes")
        XCTAssertLessThan(worstEdge, 2e-5, "edges")
        print(String(format: "Neural GPU graph, seed %d%@: %d steps, %d edges, nodes within %.2g, edges within %.2g; %d steps with commands, %d held",
                     seed, far ? " far" : "", steps, edgesSeen, worstNode, worstEdge, kicked, held))
    }

    func testTheGraphIsTheCPUs() throws {
        try check(seed: 269, far: false, steps: 60, grab: 20...40)
        try check(seed: 269, far: true, steps: 30)
    }

    /// Shots and a blast: the history's kicks.
    func testCommandsKickTheHistory() throws {
        try check(seed: 161, far: false, steps: 110)
    }
}
