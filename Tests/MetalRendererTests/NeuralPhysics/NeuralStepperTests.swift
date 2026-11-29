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

    /// The world's own commands (the spec's shots and blasts, `PhysicsWorld.command`) and its grab set before each step
    /// give the bits a rollout gives with `PileScene.apply` (the evaluation's way), kicks and all; a replay too.
    func testCommandsAndGrabGiveTheRolloutsBits() throws {
        // A small pile with a grab, a shot and a blast.
        var found: PileSpec?
        for seed in 0..<4000 {
            let spec = PileScene.spec(seed: UInt64(seed), far: false)
            if spec.grab != nil && spec.shotCount > 0 && spec.blastCount > 0 && spec.bodies.count < 120 {
                found = spec
                break
            }
        }
        let s = try XCTUnwrap(found, "no seed below 4000 with a grab, a shot and a blast")
        var grabOnly = s
        grabOnly.events = []
        let grab = s.grab!
        let eventSteps = s.events.map { (e: PileEvent) -> Int in e.step }
        let steps = max(eventSteps.max()!, grab.end) + 10
        let net = surrogate()

        let a = PileScene.world(s)
        for e in s.events {
            switch e {
            case .shot(let step, let body, let origin, let direction, let speed):
                a.command(.shoot, body: body, origin: origin, direction: direction, magnitude: speed, at: step)
            case .blast(let step, let origin, let radius, let push):
                a.command(.blast, origin: origin, radius: radius, magnitude: push, at: step, steps: 1)
            }
        }
        let stepper = NeuralStepper(surrogate: net, world: a, constants: BodyConstants.of(s, a))
        a.use(stepper)

        let b = PileScene.world(s)
        PileScene.apply(s, step: 0, to: b)
        let rollout = Rollout(network: net.network, normaliser: net.normaliser)
        var track = Rollout.Track(world: b, constants: BodyConstants.of(s, b))
        track.spec = s
        rollout.tracks.append(track)

        func run(_ w: PhysicsWorld, to end: Int) {
            while w.stepIndex < end {
                PileScene.apply(grabOnly, step: w.stepIndex, to: w)
                PhysicsPool.shared.run { w.step() }
            }
        }
        for t in 0..<steps {
            run(a, to: t + 1)
            rollout.step([0])
            // (The rollout applies the next row's events as it ends a step; the world runs them as it begins the next.)
            if !eventSteps.contains(t + 1) && bits(a) != bits(b) {
                XCTFail("the bits differ from step \(t) (seed \(s.seed), events at \(eventSteps), grab \(grab.start)-\(grab.end))")
                return
            }
        }
        XCTAssertEqual(stepper.failures, 0)
        // The shots' balls flew.
        for case .shot(_, let body, let origin, _, _) in s.events {
            XCTAssertGreaterThan(length(PhysicsMath.xyz(a.bodies[body].position) - origin), 0.3)
        }

        // A replay from the start: the commands again, the same bits.
        let first = bits(a)
        a.reset()
        a.grab = GPUPhysicsGrab()   // (the app's grab is its own, each step; this one as the run began)
        run(a, to: steps)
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
