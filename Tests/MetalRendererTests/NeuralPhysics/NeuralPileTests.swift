import XCTest
import simd
import Metal
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import NeuralPhysics
@testable import Physics

/// The neural pile (Scene+NeuralPile.swift, Scene+NeuralPhysics.swift): its world is the training world of its seed,
/// body for body, and the network steps it when the settings ask (the solver otherwise); a scene that may not be
/// stepped by it never is.
final class NeuralPileTests: XCTestCase {
    private func pile(_ stepper: PhysicsSettings.Stepper, seed: Int = 269) -> Scene {
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = stepper
        settings.physics.pileSeed = seed
        return Scene(settings)
    }

    func testTheWorldIsTheTrainingWorld() {
        for seed in [269, 129, 161] {   // (129: a heightfield and a ramp; 161: shots and a blast)
            let scene = pile(.solver, seed: seed), w = scene.physics!
            var spec = PileScene.spec(seed: UInt64(seed), far: false)
            spec.grab = nil
            let t = PileScene.world(spec)
            XCTAssertEqual(w.substeps, t.substeps)
            // The training world's bodies and its shots' balls, then the player's pool, disabled.
            XCTAssertEqual(w.bodies.count, t.bodies.count + Scene.neuralPileShotPool)
            for b in w.bodies.suffix(Scene.neuralPileShotPool) { XCTAssertNotEqual(b.info.y & PhysicsWorld.disabledBit, 0) }
            XCTAssertEqual(w.fractureCommands.count, spec.events.count)
            for (a, b) in zip(w.bodies, t.bodies) { XCTAssertEqual(a.info.y, b.info.y, "seed \(seed)") }
            XCTAssertEqual(w.statics.count, t.statics.count, "seed \(seed)")
            for (a, b) in zip(w.bodies, t.bodies) {
                for (x, y) in [(a.position, b.position), (a.rotation, b.rotation), (a.velocity, b.velocity), (a.angular, b.angular),
                               (a.invInertia, b.invInertia)] {
                    XCTAssertEqual((0..<4).map { x[$0].bitPattern }, (0..<4).map { y[$0].bitPattern }, "seed \(seed)")
                }
            }
            for (a, b) in zip(w.statics, t.statics) {
                XCTAssertEqual(a.velocity.w, b.velocity.w)   // (friction)
                XCTAssertEqual(a.angular.w, b.angular.w)     // (restitution)
            }
            XCTAssertTrue(w.stepper is SolverStepper)   // (so that its commands run: Scene+NeuralPhysics.swift)
        }
    }

    /// `pileBodies` tiles the pile: that many bodies and the shot pool, over the plane alone.
    func testPileBodiesTilesThePile() {
        var settings = SceneSettings(kind: .neuralPile)
        settings.physics.stepper = .solver
        settings.physics.pileBodies = 1000
        let w = Scene(settings).physics!
        XCTAssertEqual(w.bodies.count, 1000 + Scene.neuralPileShotPool)
        // The tiled spec's statics are the plane alone ([.plane]); the scene's floor is only drawn, not a collider.
        XCTAssertEqual(w.statics.count, PileScene.tiled(PileScene.spec(seed: 269, far: false), count: 1000).statics.count)
        XCTAssertEqual(w.statics.count, 1)
    }

    /// The seed's shots fly with the network stepping (the world runs its commands).
    func testTheSeedsShotsFly() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: NeuralModels.pileURL.path), "no network: Assets/NeuralPhysics/pile.safetensors (git lfs pull)")
        let scene = pile(.neural, seed: 161)
        let w = scene.physics!
        XCTAssertNotNil(scene.neuralStepper)
        let spec = PileScene.spec(seed: 161, far: false)
        guard case .shot(let step, let body, let origin, _, _)? = spec.events.first(where: { if case .shot = $0 { true } else { false } }) else {
            return XCTFail("seed 161 has a shot")
        }
        w.advance(to: (Float(step) + 10.5) * PhysicsWorld.stepLength)
        XCTAssertEqual(w.bodies[body].info.y & PhysicsWorld.disabledBit, 0)
        XCTAssertGreaterThan(length(PhysicsMath.xyz(w.bodies[body].position) - origin), 0.3)
        XCTAssertEqual(scene.neuralStepper?.failures, 0)
    }

    func testTheNetworkStepsItWhenAsked() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: NeuralModels.pileURL.path), "no network: Assets/NeuralPhysics/pile.safetensors (git lfs pull)")
        let scene = pile(.neural)
        let stepper = try XCTUnwrap(scene.neuralStepper)
        XCTAssertEqual(stepper.surrogate.kind, .gnn)
        let w = scene.physics!
        w.advance(to: 30.5 * PhysicsWorld.stepLength)
        XCTAssertEqual(w.stepIndex, 30)
        XCTAssertEqual(stepper.timing.steps, 30)
        XCTAssertEqual(stepper.failures, 0)
        // Every body still in the room, nothing flung off.
        for b in w.bodies where b.info.y & PhysicsWorld.disabledBit == 0 { XCTAssertLessThan(length(PhysicsMath.xyz(b.position)), 20) }
    }

    /// The network on the GPU (the default): a factory the renderer makes NeuralGPUStepper with (the module's float32
    /// weights, every body's constants), and until the renderer takes the world, the network on the CPU; the network on
    /// the CPU or the solver: no factory.
    func testTheGPUOptionLeavesTheRendererAStepper() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: NeuralModels.pileURL.path), "no network: Assets/NeuralPhysics/pile.safetensors (git lfs pull)")
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        XCTAssertEqual(SceneSettings(kind: .neuralPile).physics.stepper, .neuralGPU)
        let scene = pile(.neuralGPU)
        XCTAssertNotNil(scene.neuralStepper, "the CPU's network until the renderer gives the world to the GPU")
        let make = try XCTUnwrap(scene.gpuBodyStepper)
        let stepper = try XCTUnwrap(try make(device) as? NeuralGPUStepper)
        XCTAssertEqual(stepper.count, scene.physics!.bodies.count)
        XCTAssertNotNil(stepper.network)
        XCTAssertNil(pile(.neural).gpuBodyStepper)
        XCTAssertNil(pile(.solver).gpuBodyStepper)
    }

    func testOtherScenesKeepTheSolver() {
        var settings = SceneSettings(kind: .physics)
        settings.physics.stepper = .neural
        settings.physics.particles = 0
        settings.physics.cloth = 0
        XCTAssertNil(Scene(settings).physics?.stepper)
    }
}
