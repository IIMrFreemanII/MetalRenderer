import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// PileScene.swift: a seed builds the same pile every time, the kinds and counts are the plan's, and a shot or a
/// blast changes the velocities it should.
final class PileSceneTests: XCTestCase {
    /// The first training seed with at most `limit` bodies (a quick world to step).
    private func smallSpec(limit: Int = 24) -> PileSpec {
        for seed in UInt64(0)..<2000 {
            let spec = PileScene.spec(seed: seed, far: false)
            if spec.bodies.count <= limit { return spec }
        }
        XCTFail("no small seed")
        return PileScene.spec(seed: 0, far: false)
    }

    func testTheSameSeedGivesTheSameSpecAndBits() {
        let spec = smallSpec()
        XCTAssertEqual(String(describing: spec), String(describing: PileScene.spec(seed: spec.seed, far: false)))
        let a = PileScene.record(spec, steps: 60), b = PileScene.record(PileScene.spec(seed: spec.seed, far: false), steps: 60)
        XCTAssertEqual(a.bodyCount, spec.bodies.count + spec.shotCount)
        XCTAssertTrue(a.sameBits(as: b))
    }

    func testKindsAndCountsFallInTheirRanges() {
        var kinds: [PileKind: Int] = [:]
        var grabs = 0, events = 0
        for seed in UInt64(0)..<200 {
            let spec = PileScene.spec(seed: seed, far: false)
            kinds[spec.kind, default: 0] += 1
            XCTAssertTrue((16...512).contains(spec.bodies.count), "seed \(seed): \(spec.bodies.count) bodies")
            XCTAssertTrue((1...6).contains(spec.statics.count), "seed \(seed): \(spec.statics.count) statics")
            XCTAssertFalse(spec.statics.contains { if case .compound = $0 { return true } else { return false } })
            if let g = spec.grab {
                grabs += 1
                XCTAssertTrue((120...400).contains(g.start) && g.end <= 430 && g.end > g.start)
                XCTAssertLessThan(g.body, spec.bodies.count)
            }
            if !spec.events.isEmpty {
                events += 1
                XCTAssertTrue((1...3).contains(spec.events.count))
            }
            for b in spec.bodies {
                XCTAssertTrue((200...2000).contains(b.density) && (0.2...0.9).contains(b.friction) && (0...0.5).contains(b.restitution))
                let p = b.transform.columns.3
                XCTAssertLessThan(max(abs(p.x), abs(p.z)), 4)
                XCTAssertLessThan(p.y, 12, "seed \(seed) (\(spec.kind)): a body starts \(p.y) m up")
            }
        }
        XCTAssertEqual(kinds.count, 3)
        XCTAssertGreaterThan(kinds[.drop]!, kinds[.spill]!)
        XCTAssertTrue((15...70).contains(grabs), "\(grabs) grabs in 200")
        XCTAssertTrue((15...70).contains(events), "\(events) with shots or blasts in 200")
    }

    func testFarSpecsAreBigAndHaveTheArch() {
        for seed in UInt64(0)..<12 {
            let spec = PileScene.spec(seed: seed, far: true)
            XCTAssertTrue((600...1500).contains(spec.bodies.count), "seed \(seed): \(spec.bodies.count) bodies")
            XCTAssertEqual(spec.statics.filter { if case .compound = $0 { return true } else { return false } }.count, 1)
            XCTAssertLessThanOrEqual(spec.statics.count, 6)
            XCTAssertTrue(spec.far)
        }
    }

    func testAShotEnablesItsBallWithItsVelocity() {
        var spec = smallSpec()
        let ball = spec.bodies.count
        let direction = normalize(SIMD3<Float>(-1, 0.2, 0.1))
        spec.events = [.shot(step: 5, body: ball, origin: [3, 1, 0], direction: direction, speed: 12)]
        spec.grab = nil
        let world = PileScene.world(spec)
        XCTAssertEqual(world.bodies.count, ball + 1)
        XCTAssertNotEqual(world.bodies[ball].info.y & PhysicsWorld.disabledBit, 0)
        PileScene.apply(spec, step: 4, to: world)
        XCTAssertNotEqual(world.bodies[ball].info.y & PhysicsWorld.disabledBit, 0, "not before its step")
        PileScene.apply(spec, step: 5, to: world)
        let b = world.bodies[ball]
        XCTAssertEqual(b.info.y & PhysicsWorld.disabledBit, 0)
        XCTAssertEqual(SIMD3(b.position.x, b.position.y, b.position.z), [3, 1, 0])
        let v = SIMD3(b.velocity.x, b.velocity.y, b.velocity.z)
        XCTAssertEqual(length(v - direction * 12), 0, accuracy: 1e-5)
        world.step()
        XCTAssertLessThan(world.bodies[ball].position.x, 3, "it flies")
    }

    func testABlastPushesANearbyBody() {
        var spec = smallSpec()
        spec.grab = nil
        let at = spec.bodies[0].transform.columns.3
        spec.events = [.blast(step: 0, origin: SIMD3(at.x, at.y - 0.3, at.z), radius: 1.5, push: 6)]
        let world = PileScene.world(spec)
        let before = world.bodies.map { SIMD3($0.velocity.x, $0.velocity.y, $0.velocity.z) }
        PileScene.apply(spec, step: 0, to: world)
        let after = SIMD3(world.bodies[0].velocity.x, world.bodies[0].velocity.y, world.bodies[0].velocity.z)
        XCTAssertGreaterThan(length(after - before[0]), 0.5)
        XCTAssertGreaterThan(after.y, before[0].y, "it is pushed up and away")
    }

    func testAGrabHoldsAndLetsGo() {
        var spec = smallSpec()
        spec.grab = PileGrabTrack(body: 0, anchor: .zero, start: 3, end: 10, points: [[0, 1, 0], [1, 1, 0], [1, 2, 0]])
        spec.events = []
        let world = PileScene.world(spec)
        PileScene.apply(spec, step: 2, to: world)
        XCTAssertEqual(world.grab.target.w, 0)
        PileScene.apply(spec, step: 3, to: world)
        XCTAssertEqual(world.grab.target.w, 1)
        XCTAssertEqual(world.grab.target.x, world.bodies[0].position.x, accuracy: 1e-5, "it takes hold where the body is")
        let held = world.grab.target
        for s in 4...6 { PileScene.apply(spec, step: s, to: world) }
        let moved = SIMD3(world.grab.target.x - held.x, world.grab.target.y - held.y, world.grab.target.z - held.z)
        XCTAssertEqual(length(moved - spec.grab!.displacement(step: 6) + spec.grab!.displacement(step: 3)), 0, accuracy: 1e-4)
        PileScene.apply(spec, step: 10, to: world)
        XCTAssertEqual(world.grab.target.w, 0)
    }
}
