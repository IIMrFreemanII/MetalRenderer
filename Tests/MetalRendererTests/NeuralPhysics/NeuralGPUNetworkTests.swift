import XCTest
import Metal
import simd
import MLX
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import NeuralPhysics
@testable import Physics

/// The neural GPU stepper's network (NeuralGPUStepper+Network.swift, the network part of Shaders/NeuralStep.metal)
/// against GNNInference, with the app's network (Assets/NeuralPhysics/pile.safetensors) on a pile's real graphs: the
/// same graph in, the output within 3e-5 of GNNInference's (float32) and the same bits on every call; and the GPU's
/// whole path (its own graph, then the network) against the CPU's.
final class NeuralGPUNetworkTests: XCTestCase {
    private static var compiled: (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines)?

    private func metal() throws -> (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines) {
        if let compiled = NeuralGPUNetworkTests.compiled { return compiled }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no Metal device") }
        let shaders = SourceTree.packageRoot.appendingPathComponent("Sources/MetalRenderer/Shaders.metal")
        let pipelines = try Pipelines(device: device, source: shaders, lightTypes: 0x3F, stats: false)
        NeuralGPUNetworkTests.compiled = (device, queue, pipelines)
        return (device, queue, pipelines)
    }

    /// The solver as a stepper that hands the world to `look` at each step's start.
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

    private func write<T>(_ a: [T], into b: MTLBuffer) {
        a.withUnsafeBytes { if !$0.isEmpty { b.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
    }

    /// float16: against GNNInference in float16 (`within`, the same graph) and in float32 (`within32`).
    private func check(seed: Int, far: Bool, steps: Int, precision: NeuralGPUStepper.Precision = .float32,
                       within: Float = 3e-5, within32: Float? = nil, wholeWithin: Float = 1e-3) throws {
        let m = try metal()
        guard FileManager.default.fileExists(atPath: NeuralModels.pileURL.path) else { throw XCTSkip("no pile.safetensors (Git LFS)") }
        let surrogate = try Surrogate(url: NeuralModels.pileURL)
        let module = try XCTUnwrap(surrogate.module as? ContactGNN)
        let reference = GNNInference(module, precision: precision == .float16 ? .float16 : .float32)
        let reference32 = GNNInference(module)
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
        let scale = GraphWriter.Scale(surrogate.normaliser)
        let pack = GNNWeightPack(module, normaliser: surrogate.normaliser)
        // Two steppers: one given the CPU's graphs (the network alone), one making its own (the whole path).
        let alone = try NeuralGPUStepper(device: m.device, normaliser: surrogate.normaliser, constants: constants, weights: pack, precision: precision)
        let whole = try NeuralGPUStepper(device: m.device, normaliser: surrogate.normaliser, constants: constants, weights: pack, precision: precision)
        let B = world.bodies.count, k = PhysicsWorld.maxPairs
        func shared(_ length: Int) -> MTLBuffer { m.device.makeBuffer(length: max(length, 256), options: .storageModeShared)! }
        let bodies = shared(B * MemoryLayout<GPUPhysicsBody>.stride), statics = shared(world.statics.count * MemoryLayout<GPUPhysicsBody>.stride)
        let pairs = shared(B * k * MemoryLayout<GPUPhysicsPair>.stride), counts = shared(B * 4)
        let contacts = shared(B * k * PhysicsWorld.maxContacts * MemoryLayout<GPUPhysicsContact>.stride)
        let grab = shared(MemoryLayout<GPUPhysicsGrab>.stride), unused = shared(256)
        write(world.statics, into: statics)
        let buffers = PhysicsGPU.StepBuffers(params: unused, bodies: bodies, statics: statics, shapes: unused, samples: unused, sdfScene: unused,
                                             pairs: pairs, pairCounts: counts, contacts: contacts, start: unused, wake: unused, grab: grab,
                                             count: B, step: 0, concurrent: false)
        func run(_ encode: (ComputePass) -> Void) -> Double {
            let cmd = m.queue.makeCommandBuffer()!
            let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
            encode(Metal3Pass(enc: enc))
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
            return cmd.gpuEndTime - cmd.gpuStartTime
        }

        var track: Rollout.Track?
        var step = 0, worst: Float = 0, worst32: Float = 0, worstWhole: Float = 0, edges = 0, noEdges = 0
        let watcher = Watcher { w, before in
            if var t = track { t.advance(kicks: before); track = t } else { track = Rollout.Track(world: w, constants: constants) }
            track!.capture()
            let batch = GraphWriter.batch([track!.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil, scale: scale)
            let want = reference(surrogate.normaliser.tensors(batch))
            eval(want)
            let wanted = want.asArray(Float.self)
            let want32 = reference32(surrogate.normaliser.tensors(batch))
            eval(want32)
            let wanted32 = want32.asArray(Float.self)

            alone.loadGraph(batch)
            _ = run { alone.encodeNetworkOnly($0, pipelines: m.pipelines) }
            let got = alone.readOutput()
            _ = run { alone.encodeNetworkOnly($0, pipelines: m.pipelines) }
            XCTAssertEqual(alone.readOutput().map(\.bitPattern), got.map(\.bitPattern), "step \(step): the same bits again")
            for (x, y) in zip(got, wanted) { worst = max(worst, abs(x - y)) }
            for (x, y) in zip(got, wanted32) { worst32 = max(worst32, abs(x - y)) }

            // The whole path: the GPU's graph from the world, then the network.
            if let before {
                self.write(before, into: bodies)
                _ = run { whole.encodeCommandsWillRun($0, pipelines: m.pipelines, buffers) }
            }
            self.write(w.bodies, into: bodies)
            self.write(w.pairs, into: pairs)
            self.write(w.pairCounts, into: counts)
            self.write(w.contacts, into: contacts)
            grab.contents().storeBytes(of: w.grab, as: GPUPhysicsGrab.self)
            _ = run { whole.encodeStep($0, pipelines: m.pipelines, buffers) }
            for (x, y) in zip(whole.readOutput(), wanted) { worstWhole = max(worstWhole, abs(x - y)) }

            edges += batch.edgeCount
            if batch.edgeCount == 0 { noEdges += 1 }
            step += 1
        }
        world.use(nil)
        world.use(watcher)
        for _ in 0..<steps { world.step() }
        print(String(format: "Neural GPU network (%@), seed %d%@: %d steps (%d without edges), %d edges; output against GNNInference's (the same precision) within %.2g (the same graph), %.2g (the GPU's own graph); against float32 GNNInference's within %.2g",
                     precision.rawValue, seed, far ? " far" : "", steps, noEdges, edges, worst, worstWhole, worst32))
        // (float32: the GEMMs sum in another order than MLX's: GNNInference itself is about 1e-5 from the module. Measured:
        // 1.1e-5.)
        XCTAssertLessThan(worst, within, "the network on the same graph")
        XCTAssertLessThan(worstWhole, wholeWithin, "the whole path")
        if let within32 { XCTAssertLessThan(worst32, within32, "against float32") }
    }

    /// The forward's cost against GNNInference's (run with NEURAL_GPU_TIMING=1): a pile's graph (seed 269, 60 steps in)
    /// side by side K times, about 182, 1k, 4k and 16k bodies. The GPU's is its command buffer's GPU time; MLX's the
    /// wall time of a call and its evaluation (what NeuralStepper pays), both the median of 15 after 5 to warm up.
    func testTiming() throws {
        guard ProcessInfo.processInfo.environment["NEURAL_GPU_TIMING"] == "1" else { throw XCTSkip("NEURAL_GPU_TIMING=1 times it") }
        let m = try metal()
        let surrogate = try Surrogate(url: NeuralModels.pileURL)
        let module = try XCTUnwrap(surrogate.module as? ContactGNN)
        let reference = GNNInference(module)
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = .solver
        settings.physics.backend = .cpu
        let scene = Scene(settings), world = scene.physics!
        let spec = PileScene.spec(seed: 269, far: false)
        let shapes = world.bodies.indices.map { i in i < spec.bodies.count ? spec.bodies[i].shape : PileShape.sphere(radius: PileScene.shotBall.radius) }
        let constants = BodyConstants.of(shapes: shapes, world)
        var window: LoadedEpisode?
        var track: Rollout.Track?
        let watcher = Watcher { w, before in
            if var t = track { t.advance(kicks: before); track = t } else { track = Rollout.Track(world: w, constants: constants) }
            track!.capture()
            window = track!.window
        }
        world.use(nil)
        world.use(watcher)
        for _ in 0..<60 { world.step() }
        let pack = GNNWeightPack(module, normaliser: surrogate.normaliser), scale = GraphWriter.Scale(surrogate.normaliser)
        let B = world.bodies.count
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let reference16 = GNNInference(module, precision: .float16)
        var lines = ["| bodies | edges | GPU float32 (ms) | GPU float16 (ms) | GNNInference float32 (ms) | GNNInference float16 (ms) | encode, CPU (µs) |",
                     "|---:|---:|---:|---:|---:|---:|---:|"]
        for target in [182, 1024, 4096, 16384] {
            let K = max(1, (target + B / 2) / B)
            let batch = GraphWriter.batch(Array(repeating: window!, count: K), (0..<K).map { GraphWriter.Item(episode: $0, step: 2, noiseSeed: 0) },
                                          noise: nil, scale: scale)
            let tensors = surrogate.normaliser.tensors(batch)
            var row: [Double] = [], encode = 0.0
            for precision in NeuralGPUStepper.Precision.allCases {
                let gpu = try NeuralGPUStepper(device: m.device, normaliser: surrogate.normaliser,
                                               constants: Array((0..<K).map { _ in constants }.joined()), weights: pack, precision: precision)
                gpu.loadGraph(batch)
                var g: [Double] = []
                for k in 0..<20 {
                    let cmd = m.queue.makeCommandBuffer()!
                    let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
                    gpu.encodeNetworkOnly(Metal3Pass(enc: enc), pipelines: m.pipelines)
                    enc.endEncoding()
                    cmd.commit()
                    cmd.waitUntilCompleted()
                    if k >= 5 { g.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000) }
                }
                row.append(median(g))
                if precision == .float32 {
                    // The CPU's side: one forward's encoding (the step's network part), 200 into one encoder, not run.
                    let cmd = m.queue.makeCommandBuffer()!
                    let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
                    var c: [Double] = []
                    for _ in 0..<200 {
                        let t0 = Date()
                        gpu.encodeNetworkOnly(Metal3Pass(enc: enc), pipelines: m.pipelines)
                        c.append(Date().timeIntervalSince(t0) * 1e6)
                    }
                    enc.endEncoding()
                    encode = median(c)
                }
            }
            for r in [reference, reference16] {
                var x: [Double] = []
                for k in 0..<20 {
                    let t0 = Date()
                    let out = r(tensors)
                    eval(out)
                    if k >= 5 { x.append(Date().timeIntervalSince(t0) * 1000) }
                }
                row.append(median(x))
            }
            lines.append(String(format: "| %d | %d | %.2f | %.2f | %.2f | %.2f | %.1f |", K * B, batch.edgeCount, row[0], row[1], row[2], row[3], encode))
        }
        print("Neural GPU network timing:\n" + lines.joined(separator: "\n"))
    }

    func testTheNetworkIsGNNInferences() throws {
        try check(seed: 269, far: false, steps: 40)
        try check(seed: 269, far: true, steps: 10)
    }

    /// float16 (the weights and latents in half, the products accumulating in float): near GNNInference's float16, and
    /// near float32 as GNNInference's float16 is (ContactGNNTests allows it 5e-2).
    func testFloat16() throws {
        try check(seed: 269, far: false, steps: 40, precision: .float16, within: 1, within32: 1, wholeWithin: 1)
        try check(seed: 269, far: true, steps: 10, precision: .float16, within: 1, within32: 1, wholeWithin: 1)
    }
}
