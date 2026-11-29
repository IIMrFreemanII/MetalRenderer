import XCTest
import Metal
import simd
import MLX
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import NeuralPhysics
@testable import Physics

/// The neural GPU stepper's whole step (graph, network, moves: NeuralGPUStepper.encodeStep) against NeuralStepper's
/// (Track.advance and capture, GraphWriter, Rollout.predict with GNNInference in float32, Rollout.moveBodies and hold),
/// one step at a time from the same world (its bodies, pairs and contacts as the step's start leaves them): the moved
/// bodies within 1e-4 m (and their rotations within 1e-4), through a grab and through shots and a blast; and two
/// steppers given the same steps move the bodies to the same bits.
final class NeuralGPUMoveTests: XCTestCase {
    private static var compiled: (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines)?

    private func metal() throws -> (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines) {
        if let compiled = NeuralGPUMoveTests.compiled { return compiled }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no Metal device") }
        let shaders = SourceTree.packageRoot.appendingPathComponent("Sources/MetalRenderer/Shaders.metal")
        let pipelines = try Pipelines(device: device, source: shaders, lightTypes: 0x3F, stats: false)
        NeuralGPUMoveTests.compiled = (device, queue, pipelines)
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

    /// One GPU stepper and the world's buffers it steps.
    private struct Side {
        let stepper: NeuralGPUStepper
        let bodies: MTLBuffer, pairs: MTLBuffer, counts: MTLBuffer, contacts: MTLBuffer, grab: MTLBuffer
        let buffers: PhysicsGPU.StepBuffers
    }

    private func check(seed: Int, steps: Int, grab: ClosedRange<Int>? = nil) throws {
        let m = try metal()
        guard FileManager.default.fileExists(atPath: NeuralModels.pileURL.path) else { throw XCTSkip("no pile.safetensors (Git LFS)") }
        let surrogate = try Surrogate(url: NeuralModels.pileURL)   // (float32: GNNInference's default)
        let module = try XCTUnwrap(surrogate.module as? ContactGNN)
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = .solver
        settings.physics.backend = .cpu
        settings.physics.pileSeed = seed
        let scene = Scene(settings), world = scene.physics!
        let spec = PileScene.spec(seed: UInt64(seed), far: false)
        let shapes = world.bodies.indices.map { i in i < spec.bodies.count ? spec.bodies[i].shape : PileShape.sphere(radius: PileScene.shotBall.radius) }
        let constants = BodyConstants.of(shapes: shapes, world)
        let scale = GraphWriter.Scale(surrogate.normaliser)
        let pack = GNNWeightPack(module, normaliser: surrogate.normaliser)
        let B = world.bodies.count, k = PhysicsWorld.maxPairs
        func shared(_ length: Int) -> MTLBuffer { m.device.makeBuffer(length: max(length, 256), options: .storageModeShared)! }
        let statics = shared(world.statics.count * MemoryLayout<GPUPhysicsBody>.stride), unused = shared(256)
        write(world.statics, into: statics)
        func side() throws -> Side {
            let bodies = shared(B * MemoryLayout<GPUPhysicsBody>.stride), pairs = shared(B * k * MemoryLayout<GPUPhysicsPair>.stride)
            let counts = shared(B * 4), contacts = shared(B * k * PhysicsWorld.maxContacts * MemoryLayout<GPUPhysicsContact>.stride)
            let grab = shared(MemoryLayout<GPUPhysicsGrab>.stride)
            let stepper = try NeuralGPUStepper(device: m.device, normaliser: surrogate.normaliser, constants: constants, weights: pack,
                                               substeps: world.substeps)
            return Side(stepper: stepper, bodies: bodies, pairs: pairs, counts: counts, contacts: contacts, grab: grab,
                        buffers: PhysicsGPU.StepBuffers(params: unused, bodies: bodies, statics: statics, shapes: unused, samples: unused,
                                                        sdfScene: unused, pairs: pairs, pairCounts: counts, contacts: contacts, start: unused,
                                                        wake: unused, grab: grab, count: B, step: 0, concurrent: false))
        }
        let sides = [try side(), try side()]
        func run(_ encode: (ComputePass) -> Void) {
            let cmd = m.queue.makeCommandBuffer()!
            let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
            encode(Metal3Pass(enc: enc))
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
        }

        let reference = GNNInference(module)
        var track: Rollout.Track?
        var step = 0, moved = 0, held = 0, kicked = 0, worst: Float = 0, worstTurn: Float = 0
        let watcher = Watcher { w, before in
            // The CPU's step on a copy of the bodies (NeuralStepper.step's parts).
            if var t = track { t.advance(kicks: before); track = t } else { track = Rollout.Track(world: w, constants: constants) }
            track!.capture()
            let batch = GraphWriter.batch([track!.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil, scale: scale)
            let out = Rollout.predict(reference, surrogate.normaliser, batch)
            let saved = w.bodies
            _ = out.withUnsafeBufferPointer { o in batch.moving.withUnsafeBufferPointer { mv in track!.move(o, base: 0, moving: mv) } }
            let want = w.bodies
            w.bodies = saved

            // The GPU's, from the same world, on both steppers.
            var got: [[GPUPhysicsBody]] = []
            for s in sides {
                if let before {
                    self.write(before, into: s.bodies)
                    run { s.stepper.encodeCommandsWillRun($0, pipelines: m.pipelines, s.buffers) }
                }
                self.write(saved, into: s.bodies)
                self.write(w.pairs, into: s.pairs)
                self.write(w.pairCounts, into: s.counts)
                self.write(w.contacts, into: s.contacts)
                s.grab.contents().storeBytes(of: w.grab, as: GPUPhysicsGrab.self)
                run { s.stepper.encodeStep($0, pipelines: m.pipelines, s.buffers) }
                got.append(Array(UnsafeBufferPointer(start: s.bodies.contents().bindMemory(to: GPUPhysicsBody.self, capacity: B), count: B)))
            }
            let at = "seed \(seed), step \(step)"
            for i in 0..<B {
                let g = got[0][i], c = want[i]
                XCTAssertEqual(g.info.y, c.info.y, "\(at): body \(i)'s flags")
                worst = max(worst, length(PhysicsMath.xyz(g.position) - PhysicsMath.xyz(c.position)))
                worstTurn = max(worstTurn, 1 - abs(dot(g.rotation, c.rotation)))
                for (x, y) in [(g.position, got[1][i].position), (g.rotation, got[1][i].rotation), (g.velocity, got[1][i].velocity),
                               (g.angular, got[1][i].angular)] {
                    XCTAssertEqual((0..<4).map { x[$0].bitPattern }, (0..<4).map { y[$0].bitPattern }, "\(at): body \(i), two steppers")
                }
                if batch.moving[i] > 0 { moved += 1 }
            }
            if w.grab.target.w > 0 { held += 1 }
            if before != nil { kicked += 1 }
            step += 1
        }
        world.use(nil)
        world.use(watcher)
        for s in 0..<steps {
            if let grab, grab.contains(s) {
                let b = world.bodies[3]
                world.grab = GPUPhysicsGrab(target: SIMD4(PhysicsMath.xyz(b.position) + [0, 0.05, 0], 1), anchor: SIMD4(0.01, 0, 0, 0), body: 3)
            } else {
                world.grab = GPUPhysicsGrab()
            }
            world.step()
        }
        XCTAssertEqual(sides[0].stepper.failures, 0)
        print(String(format: "Neural GPU step, seed %d: %d steps, %d body moves, %d held, %d with commands; positions within %.2g m, rotations within %.2g of NeuralStepper's",
                     seed, steps, moved, held, kicked, worst, worstTurn))
        XCTAssertGreaterThan(moved, 0)
        XCTAssertLessThan(worst, 1e-4, "positions")
        XCTAssertLessThan(worstTurn, 1e-4, "rotations")
    }

    func testAStepIsNeuralSteppers() throws {
        try check(seed: 269, steps: 50, grab: 15...35)
    }

    /// Shots and a blast: the kicks through the history into the moves.
    func testCommands() throws {
        try check(seed: 161, steps: 110)
    }
}
