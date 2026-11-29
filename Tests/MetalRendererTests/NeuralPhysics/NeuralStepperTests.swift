import XCTest
import simd
import MLX
import MLXNN
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// NeuralStepper.swift: a world stepping itself with the network gives the bits a rollout of the same pile gives, and
/// a replay from its start gives them again. The shapes and constants of a world built through any SDF shapes.
final class NeuralStepperTests: XCTestCase {
    /// A small pile, without its grab and events (a stepper's world runs no commands yet).
    private func pile() -> PileSpec {
        var s = PileScene.spec(seed: 19, far: false)
        s.grab = nil
        s.events = []
        return s
    }

    /// A small untrained network whose outputs are small (std 0.05 m/s): the bodies move, nothing explodes.
    private func surrogate() -> Surrogate {
        var n = Normaliser.identity
        n.targetStd = .init(repeating: 0.05, count: FeatureLayout.target)
        MLXRandom.seed(3)
        let net = ContactGNN(width: 32, rounds: 2)
        eval(net)
        return Surrogate(net, kind: .gnn, normaliser: n)
    }

    private func bits(_ w: PhysicsWorld) -> [UInt32] {
        w.bodies.flatMap { b in [b.position, b.rotation, b.velocity, b.angular, b.prevPosition, b.prevRotation].flatMap { v in (0..<4).map { v[$0].bitPattern } } + [b.info.y] }
    }

    func testSteppingItselfGivesTheRolloutsBits() {
        let s = pile(), net = surrogate(), steps = 90
        let a = PileScene.world(s)
        let stepper = NeuralStepper(surrogate: net, world: a, constants: BodyConstants.of(s, a))
        a.use(stepper)
        let b = PileScene.world(s)
        let rollout = Rollout(network: net.network, normaliser: net.normaliser)
        rollout.tracks.append(Rollout.Track(world: b, constants: BodyConstants.of(s, b)))
        for _ in 0..<steps {
            PhysicsPool.shared.run { a.step() }
            rollout.step([0])
        }
        XCTAssertEqual(a.stepIndex, steps)
        XCTAssertEqual(bits(a), bits(b))
        XCTAssertEqual(stepper.timing.steps, steps)
        XCTAssertEqual(stepper.failures, 0)
        let moved = zip(a.bodies, PileScene.world(s).bodies).filter { length(PhysicsMath.xyz($0.position) - PhysicsMath.xyz($1.position)) > 0.01 }
        XCTAssertGreaterThan(moved.count, 0)

        // Back to the start and on again (time run back): the same steps.
        let first = bits(a)
        a.advance(to: 0)
        XCTAssertEqual(a.stepIndex, 0)
        a.advance(to: (Float(steps) + 0.5) * PhysicsWorld.stepLength)
        XCTAssertEqual(a.stepIndex, steps)
        XCTAssertEqual(bits(a), first)
    }

    func testShapesFromSDFShapes() {
        XCTAssertNotNil(PileShape(sdf: SDFShape(.box(halfExtents: [0.1, 0.2, 0.3], rounding: 0.01))))
        if case .cylinder(let h, let r)? = PileShape(sdf: SDFShape(.cylinder(halfHeight: 0.2, radius: 0.1))) {
            XCTAssertEqual(h, 0.2)
            XCTAssertEqual(r, 0.1)
        } else {
            XCTFail("a cylinder")
        }
        XCTAssertNil(PileShape(sdf: SDFShape(.capsule(halfLength: 0.2, radius: 0.1))))
        XCTAssertNil(PileShape(sdf: SDFShape([SDFShape.Node(.sphere(radius: 0.1), at: [0.1, 0, 0])])))
        // Constants of a pile's world from its SDF shapes are its spec's.
        let s = pile(), w = PileScene.world(s)
        let shapes = s.bodies.map { PileShape(sdf: $0.shape.sdf)! }
        let mine = BodyConstants.of(shapes: shapes, w), theirs = BodyConstants.of(s, w)
        for (x, y) in zip(mine, theirs) {
            XCTAssertEqual(x.kind, y.kind)
            XCTAssertEqual(x.extents, y.extents)
            XCTAssertEqual(x.logMass, y.logMass)
        }
    }
}
