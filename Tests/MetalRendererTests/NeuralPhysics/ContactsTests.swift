import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// Contacts.swift: the contacts found again from an episode's recorded rows are the live solver's, bit for bit, so the
/// dataset needn't keep them.
final class ContactsTests: XCTestCase {
    /// A small pile, with a grab and a shot forced in so that both paths run.
    private func spec() -> PileSpec {
        var s = PileScene.spec(seed: 0, far: false)
        for seed in UInt64(0)..<500 {
            let c = PileScene.spec(seed: seed, far: false)
            if c.bodies.count <= 40 { s = c; break }
        }
        s.grab = PileGrabTrack(body: 0, anchor: [0.01, 0, 0], start: 40, end: 120, points: [.zero, [0.5, 0.6, 0], [1, 0.4, 0.3]])
        s.events = [.shot(step: 60, body: s.bodies.count, origin: [3, 1, 0], direction: normalize(SIMD3(-1, 0, 0)), speed: 12),
                    .blast(step: 150, origin: [0, 0.3, 0], radius: 1.5, push: 4)]
        return s
    }

    func testContactsFoundAgainAreTheLiveOnes() {
        let s = spec(), steps = 240
        let episode = PileScene.record(s, steps: steps)

        // The live run: the same world, its steps through a stepper that keeps what each step's start found.
        let world = PileScene.world(s)
        let recorder = ContactRecorder(bodyCount: world.bodies.count)
        world.use(recorder)
        for t in 0..<steps {
            PileScene.apply(s, step: t, to: world)
            world.step()
        }
        let live = recorder.contacts
        XCTAssertEqual(live.steps, steps)
        XCTAssertGreaterThan(live.pairBodies.count, 2 * steps, "the pile should touch the floor and itself")
        XCTAssertTrue(live.pairBodies.contains { $0 < 0 } && stride(from: 1, to: live.pairBodies.count, by: 2).contains { live.pairBodies[$0] >= 0 },
                      "pairs with statics and with bodies")

        let found = StepContacts.find(s, episode)
        XCTAssertEqual(found.pairStarts, live.pairStarts)
        XCTAssertEqual(found.flags, live.flags)
        XCTAssertTrue(found.sameBits(as: live))
    }

    /// The normal points out of B into A, and a pair that overlaps has a negative separation along it.
    func testANormalPointsIntoA() {
        let w = PhysicsWorld(substeps: 8)
        w.addPlane(point: .zero, normal: [0, 1, 0])
        w.addBody(sdf: 0, SDFShape(.sphere(radius: 0.1)), transform: translate([0, 0.095, 0]), instance: 0)
        w.finish()
        var c = StepContacts(bodyCount: 1)
        PhysicsPool.shared.run { _ = w.beginStep() }
        c.append(w)
        XCTAssertEqual(c.pairBodies, [0, -1])
        XCTAssertEqual(c.pairData[0], -0.005, accuracy: 1e-4)
        XCTAssertEqual(SIMD3(c.pairData[1], c.pairData[2], c.pairData[3]), [0, 1, 0])
        XCTAssertEqual(c.pairData[5], -0.005, accuracy: 1e-4, "the ball's point is its bottom")
    }
}
