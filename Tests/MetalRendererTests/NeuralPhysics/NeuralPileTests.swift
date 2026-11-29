import XCTest
import simd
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
        for seed in [269, 129] {   // (129: a heightfield and a ramp)
            let scene = pile(.solver, seed: seed), w = scene.physics!
            var spec = PileScene.spec(seed: UInt64(seed), far: false)
            spec.grab = nil
            spec.events = []
            let t = PileScene.world(spec)
            XCTAssertEqual(w.substeps, t.substeps)
            XCTAssertEqual(w.bodies.count, t.bodies.count)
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
            XCTAssertNil(w.stepper)
        }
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
        for b in w.bodies { XCTAssertLessThan(length(PhysicsMath.xyz(b.position)), 20) }
    }

    func testOtherScenesKeepTheSolver() {
        var settings = SceneSettings(kind: .physics)
        settings.physics.stepper = .neural
        settings.physics.particles = 0
        settings.physics.cloth = 0
        XCTAssertNil(Scene(settings).physics?.stepper)
    }
}
