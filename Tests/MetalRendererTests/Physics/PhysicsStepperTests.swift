import XCTest
import simd
@testable import EngineCore
@testable import Physics

/// PhysicsStepper.swift: a world stepped through the hook by the solver itself (`SolverStepper`) gives the same bits as
/// one without, held, replayed and asleep alike; a stepper sees only what moves, and forgets on a replay; and the
/// worlds a stepper can't take say why.
final class PhysicsStepperTests: XCTestCase {
    /// A pile of boxes, spheres and cylinders over a floor, a static shelf and a ramp, dropped from a seed's spots.
    private func pile(seed: UInt64 = 7, count: Int = 24) -> PhysicsWorld {
        let w = PhysicsWorld(substeps: 16)
        w.addPlane(point: .zero, normal: [0, 1, 0])
        w.addStatic(sdf: 100, SDFShape(.box(halfExtents: [0.6, 0.05, 0.4])), transform: translate([0.8, 0.5, 0]))
        w.addStatic(sdf: 101, SDFShape(.box(halfExtents: [0.8, 0.05, 0.5])), transform: translate([-0.9, 0.3, 0]) * rotate(0.35, [0, 0, 1]))
        var rng = SplitMix64(seed: seed)
        func next() -> Float { rng.next() }
        for i in 0..<count {
            let shape: SDFShape
            switch i % 3 {
            case 0: shape = SDFShape(.box(halfExtents: SIMD3(0.06 + 0.1 * next(), 0.06 + 0.1 * next(), 0.06 + 0.1 * next())))
            case 1: shape = SDFShape(.sphere(radius: 0.06 + 0.08 * next()))
            default: shape = SDFShape(.cylinder(halfHeight: 0.05 + 0.1 * next(), radius: 0.05 + 0.08 * next()))
            }
            let at = SIMD3<Float>(2 * next() - 1, 0.8 + 0.3 * Float(i), 0.6 * next() - 0.3)
            w.addBody(sdf: i, shape, transform: translate(at) * rotate(6 * next(), normalize(SIMD3(next(), next(), next()) + 0.1)),
                      instance: i, friction: 0.3 + 0.5 * next(), restitution: 0.4 * next(),
                      velocity: SIMD3(next() - 0.5, 0, next() - 0.5), spin: SIMD3(next(), next(), next()) * 2)
        }
        w.finish()
        return w
    }

    /// Every field a step writes, as bits: equal worlds have equal ones.
    private func bits(_ w: PhysicsWorld) -> [UInt32] {
        w.bodies.flatMap { b -> [UInt32] in
            [b.position, b.rotation, b.velocity, b.angular, b.prevPosition, b.prevRotation].flatMap { v in
                [v.x.bitPattern, v.y.bitPattern, v.z.bitPattern, v.w.bitPattern]
            } + [b.info.x, b.info.y, b.info.z, b.info.w]
        }
    }

    /// Steps both worlds `steps` steps, with a grab of body 3 dragged sideways over steps 120-210.
    private func stepBoth(_ a: PhysicsWorld, _ b: PhysicsWorld, steps: Int, check: (Int) -> Void = { _ in }) {
        for s in 0..<steps {
            for w in [a, b] {
                if s == 120 { w.grab = GPUPhysicsGrab(target: SIMD4(PhysicsMath.xyz(w.bodies[3].position) + [0, 0.5, 0], 1), anchor: .zero, body: 3) }
                if s > 120 && s < 210 { w.grab.target.x += 0.01 }
                if s == 210 { w.grab.target.w = 0 }
                w.step()
            }
            check(s)
        }
    }

    func testSolverStepperGivesTheSolversBits() {
        let plain = pile(), hooked = pile()
        hooked.use(SolverStepper())
        stepBoth(plain, hooked, steps: 600) { s in
            if s % 60 == 59 { XCTAssertEqual(bits(plain), bits(hooked), "step \(s)") }
        }
        XCTAssertEqual(bits(plain), bits(hooked))
        let asleep = hooked.bodies.filter { $0.info.y & PhysicsWorld.asleep != 0 }.count
        XCTAssertGreaterThan(asleep, 0, "the pile should have settled and slept by 10 s")
    }

    /// Going back in time replays from the start: the hooked world's replay is its first run, bit for bit.
    func testReplayThroughTheHookIsTheSame() {
        let w = pile()
        w.use(SolverStepper())
        let half = PhysicsWorld.stepLength / 2   // (a time's steps round down)
        w.advance(to: 4 + half)
        let first = bits(w)
        w.advance(to: 6 + half)
        w.advance(to: 4 + half)   // (back: from the start)
        XCTAssertEqual(w.stepIndex, 240)
        XCTAssertEqual(bits(w), first)
    }

    /// A stepper that records what it is given and moves nothing: it sees the moving list's bodies only, the step's
    /// pairs, and a reset on a replay; and the world's own stages (sleep) still run around it.
    func testStepperSeesTheMovingBodiesAndResets() {
        final class Recorder: RigidBodyStepper {
            var steps = 0, resets = 0, sawPairs = false
            var moved: Set<Int32> = []
            func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams) {
                steps += 1
                moved.formUnion(world.movingBodies)
                if world.pairCounts.contains(where: { $0 > 0 }) { sawPairs = true }
                XCTAssertEqual(p.gravity.y, -9.81, accuracy: 1e-6)
            }
            func reset(_ world: PhysicsWorld) { resets += 1 }
        }
        let w = PhysicsWorld(substeps: 8)
        w.addPlane(point: .zero, normal: [0, 1, 0])
        let box = w.addBody(sdf: 0, SDFShape(.box(halfExtents: [0.2, 0.2, 0.2])), transform: translate([0, 0.19, 0]), instance: 0)
        let ball = w.addBody(sdf: 1, SDFShape(.sphere(radius: 0.1)), transform: translate([1, 0.099, 0]), instance: 1)
        w.finish()
        let r = Recorder()
        w.use(r)
        w.advance(to: 1 + PhysicsWorld.stepLength / 2)
        XCTAssertEqual(r.steps, 60)
        XCTAssertEqual(r.moved, [Int32(box), Int32(ball)])
        XCTAssertTrue(r.sawPairs, "the narrow phase should have run before the stepper: both touch the floor")
        XCTAssertEqual(PhysicsMath.xyz(w.bodies[box].position), [0, 0.19, 0], "the stepper moved nothing, so nothing moved")
        // Still for over half a second: `settle` put them to sleep around a stepper that moves nothing.
        XCTAssertNotEqual(w.bodies[box].info.y & PhysicsWorld.asleep, 0)
        w.advance(to: 0.5)
        XCTAssertEqual(r.resets, 1)
        w.use(nil)
        XCTAssertNil(w.stepper)
    }

    func testWorldsAStepperCantTakeSayWhy() {
        XCTAssertEqual(pile().stepperBlockers, [])
        let w = PhysicsWorld(substeps: 8)
        w.addPlane(point: .zero, normal: [0, 1, 0])
        w.addParticle(at: [0, 1, 0], radius: 0.05, instance: 0)
        let a = w.addBody(sdf: 0, SDFShape(.box(halfExtents: [0.1, 0.1, 0.1])), transform: translate([0, 1, 0]), instance: 1)
        let b = w.addBody(sdf: 0, SDFShape(.box(halfExtents: [0.1, 0.1, 0.1])), transform: translate([0, 1.2, 0]), instance: 2)
        w.addJoint(a, b, at: [0, 1.1, 0], axis: [0, 1, 0], reference: [1, 0, 0], .ball(swing: 0.5, twist: -0.2...0.2))
        w.finish()
        XCTAssertEqual(w.stepperBlockers, ["particles", "joints"])
    }
}
