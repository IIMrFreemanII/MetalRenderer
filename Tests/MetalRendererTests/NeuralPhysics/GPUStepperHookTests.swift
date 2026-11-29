import XCTest
import Metal
import simd
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import NeuralPhysics
@testable import Physics

/// The GPU path's stepper hook (PhysicsStepper.swift's GPURigidBodyStepper, PhysicsGPU.encodeStepper): what a stepper
/// on the GPU sees each step (the pairs, their contacts, the bodies after the commands and waking, the step's first
/// poses) is what the CPU's `beginStep` gives a stepper, from the same state.
final class GPUStepperHookTests: XCTestCase {
    private static var compiled: (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines, copy: MTLComputePipelineState)?

    private func metal() throws -> (device: MTLDevice, queue: MTLCommandQueue, pipelines: Pipelines, copy: MTLComputePipelineState) {
        if let compiled = GPUStepperHookTests.compiled { return compiled }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no Metal device") }
        let shaders = SourceTree.packageRoot.appendingPathComponent("Sources/MetalRenderer/Shaders.metal")
        let pipelines = try Pipelines(device: device, source: shaders, lightTypes: 0x3F, stats: false)
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            kernel void copyWords(device const uint4* from [[buffer(0)]], device uint4* to [[buffer(1)]],
                                  constant uint& n [[buffer(2)]], uint i [[thread_position_in_grid]]) {
                if (i < n) to[i] = from[i];
            }
            """, options: nil)
        let copy = try device.makeComputePipelineState(function: library.makeFunction(name: "copyWords")!)
        GPUStepperHookTests.compiled = (device, queue, pipelines, copy)
        return (device, queue, pipelines, copy)
    }

    /// A stepper that moves nothing: it keeps what it was given (the bodies, the first poses) and counts the steps
    /// whose commands it was told of.
    private final class CaptureStepper: GPURigidBodyStepper {
        let copy: MTLComputePipelineState
        let bodies: MTLBuffer, start: MTLBuffer
        var commandSteps: [Int] = []
        init(device: MTLDevice, copy: MTLComputePipelineState, count: Int) {
            self.copy = copy
            bodies = device.makeBuffer(length: max(count, 1) * MemoryLayout<GPUPhysicsBody>.stride, options: .storageModeShared)!
            start = device.makeBuffer(length: max(count, 1) * 32, options: .storageModeShared)!
        }
        private func words(_ enc: ComputePass, _ from: MTLBuffer, _ to: MTLBuffer, bytes: Int) {
            var n = UInt32(bytes / 16)
            enc.setComputePipelineState(copy)
            enc.setBuffer(from, offset: 0, index: 0)
            enc.setBuffer(to, offset: 0, index: 1)
            enc.setBytes(&n, length: 4, index: 2)
            enc.dispatchThreads(MTLSize(width: Int(n), height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        func encodeCommandsWillRun(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) { commandSteps.append(b.step) }
        func encodeStep(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {
            words(enc, b.bodies, bodies, bytes: b.count * MemoryLayout<GPUPhysicsBody>.stride)
            words(enc, b.start, start, bytes: b.count * 32)
        }
        func encodeReset(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers) {}
        func read<T>(_ b: MTLBuffer, _ type: T.Type, _ n: Int) -> [T] {
            Array(UnsafeBufferPointer(start: b.contents().bindMemory(to: T.self, capacity: n), count: n))
        }
    }

    private func pile(seed: Int, far: Bool) -> Scene {
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = .solver
        settings.physics.backend = .cpu
        settings.physics.pileSeed = seed
        settings.physics.pileFar = far
        return Scene(settings)
    }

    /// Steps a pile 60 steps with the solver on the CPU; before each, the GPU's copy of the world is given the CPU's
    /// bodies and steps once with a stepper that keeps what it sees.
    ///
    /// Exactly the same: every pair (partner, owner), the bodies' flags and still times after the commands and waking,
    /// the step's first poses, the steps whose commands the stepper is told of.
    ///
    /// Not exactly: the contacts. The GPU's narrow phase is the CPU's algorithm (`physCollide`, `PhysicsWorld.collide`)
    /// in fast math, and its manifold's choices (which of two candidates within the merge radius stays, which of four
    /// points gives way to the largest area) flip on rounding: then a contact moves by millimetres (mostly a sphere on
    /// a box: 2 to 3% of those pairs), and a box's corners tied in depth give another "deepest". Measured on seeds 39,
    /// 269 and 269 far: a contact against the CPU's nearest p50 1e-7, its pair's deepest separation p99 2e-4 m and at
    /// most 1.1 cm, a pair's contact count other in 1 of 10,000.
    private func check(seed: Int, far: Bool, steps: Int = 60) throws {
        let m = try metal()
        let cpuScene = pile(seed: seed, far: far), gpuScene = pile(seed: seed, far: far)
        let world = cpuScene.physics!, gpuWorld = gpuScene.physics!
        let sdf = try SDFBuffers(device: m.device, scene: gpuScene)
        let gpu = try PhysicsGPU(device: m.device, world: gpuWorld, sdfScene: sdf.scene, sdfResources: sdf.buffers, slots: 1)
        let n = world.bodies.count, k = PhysicsWorld.maxPairs, c = PhysicsWorld.maxContacts
        let stepper = CaptureStepper(device: m.device, copy: m.copy, count: n)
        gpuWorld.use(nil)
        gpuWorld.useOnGPU(stepper)
        gpu.sendCommands()
        var owned = 0, countMismatch = 0, cpuCommandSteps: [Int] = []
        var nearest: [Float] = [], separation: [Float] = []
        for step in 0..<steps {
            gpu.writeBodies(world.bodies)
            let cmd = m.queue.makeCommandBuffer()!
            let enc = cmd.makeComputeCommandEncoder(dispatchType: .serial)!
            gpu.encodeSteps(Metal3Pass(enc: enc), pipelines: m.pipelines, steps: 1)
            enc.endEncoding()
            cmd.commit()
            var cpuPairs: [GPUPhysicsPair] = [], cpuCounts: [UInt32] = [], cpuContacts: [GPUPhysicsContact] = []
            var cpuBodies: [GPUPhysicsBody] = [], cpuStart: [SIMD8<Float>] = []
            if world.fractureCommands.contains(where: { UInt32(step) >= $0.info.x && UInt32(step) < $0.info.x + $0.info.w }) {
                cpuCommandSteps.append(step)
            }
            PhysicsPool.shared.run {
                let (p, start) = world.beginStep()
                cpuPairs = world.pairs
                cpuCounts = world.pairCounts
                cpuContacts = world.contacts
                cpuBodies = world.bodies
                cpuStart = start
                world.stepper!.step(world, p)
                world.endStep(p, start)
            }
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
            let (pairs, counts, contacts) = gpu.readPairs()
            let bodies = stepper.read(stepper.bodies, GPUPhysicsBody.self, n)
            let start = stepper.read(stepper.start, SIMD4<Float>.self, 2 * n)
            let at = "seed \(seed)\(far ? " far" : ""), step \(step)"
            for i in 0..<n {
                XCTAssertEqual(bodies[i].info.y, cpuBodies[i].info.y, "\(at): body \(i)'s flags")
                XCTAssertEqual(bodies[i].prevPosition.w, cpuBodies[i].prevPosition.w, "\(at): body \(i)'s still time")
                XCTAssertEqual(start[2 * i], cpuStart[i].lowHalf, "\(at): body \(i)'s first position")
                XCTAssertEqual(start[2 * i + 1], cpuStart[i].highHalf, "\(at): body \(i)'s first rotation")
                // (A shot's or a blast's push: the GPU's in fast math.)
                XCTAssertLessThan(simd_reduce_max(abs(bodies[i].velocity - cpuBodies[i].velocity)), 1e-5, "\(at): body \(i)'s velocity")
                XCTAssertEqual(bodies[i].angular, cpuBodies[i].angular, "\(at): body \(i)'s angular velocity")
                XCTAssertEqual(counts[i], cpuCounts[i], "\(at): body \(i)'s pairs")
                guard counts[i] == cpuCounts[i] else { continue }
                for e in (i * k)..<(i * k + Int(counts[i])) {
                    let g = pairs[e], q = cpuPairs[e]
                    XCTAssertEqual(g.partner, q.partner, "\(at): entry \(e)'s partner")
                    XCTAssertEqual(g.link, q.link, "\(at): entry \(e)'s owner")
                    guard g.link == UInt32(e), q.link == UInt32(e), g.contacts + q.contacts > 0 else { continue }
                    owned += 1
                    guard g.contacts == q.contacts else { countMismatch += 1; continue }
                    func diff(_ a: GPUPhysicsContact, _ b: GPUPhysicsContact) -> Float {
                        max(simd_reduce_max(abs(a.normal - b.normal)), simd_reduce_max(abs(a.anchorA - b.anchorA)),
                            simd_reduce_max(abs(a.anchorB - b.anchorB)))
                    }
                    var deepG: Float = .infinity, deepC: Float = .infinity
                    for j in 0..<Int(g.contacts) {
                        let x = contacts[e * c + j]
                        nearest.append((0..<Int(g.contacts)).map { diff(x, cpuContacts[e * c + $0]) }.min()!)
                        deepG = min(deepG, x.normal.w)
                        deepC = min(deepC, cpuContacts[e * c + j].normal.w)
                    }
                    separation.append(abs(deepG - deepC))
                }
            }
        }
        XCTAssertEqual(stepper.commandSteps, cpuCommandSteps, "the steps whose commands the stepper was told of")
        nearest.sort()
        separation.sort()
        XCTAssertFalse(separation.isEmpty)
        guard !separation.isEmpty else { return }
        let p50 = nearest[nearest.count / 2], p99 = separation[separation.count * 99 / 100], most = separation.last!
        print(String(format: "GPU stepper hook, seed %d%@: %d contacts, against the CPU's nearest p50 %.2g; %d pairs' deepest separation p99 %.2g, max %.2g m; %d of other counts; commands at %@",
                     seed, far ? " far" : "", nearest.count, p50, separation.count, p99, most, countMismatch, "\(cpuCommandSteps)"))
        XCTAssertLessThan(p50, 1e-5)
        XCTAssertLessThan(p99, 1e-3)
        XCTAssertLessThan(most, 0.02)
        XCTAssertLessThanOrEqual(countMismatch * 1000, owned, "a pair's contact count other in more than 1 in 1,000")
    }

    func testTheGPUGivesAStepperTheCPUsContacts() throws {
        try check(seed: 39, far: false)
        try check(seed: 269, far: false)
        try check(seed: 269, far: true)
    }

    /// A pile with shots and a blast: the command kernel's pushes are the CPU's.
    func testCommandsWithoutFractures() throws {
        try check(seed: 161, far: false, steps: 120)
    }
}
