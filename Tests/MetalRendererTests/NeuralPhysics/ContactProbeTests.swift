import XCTest
import simd
import EngineCore
@testable import NeuralPhysics
@testable import Physics

/// The probe's edges (ContactProbe.swift) against the narrow phase's (StepContacts.find) on recorded episodes: every
/// pair the narrow phase touches is a probe pair, the probe's separation is near the narrow phase's deepest where both
/// overlap, and its normal points the same way.
final class ContactProbeTests: XCTestCase {
    private struct Stats {
        var narrowEdges = 0, probeEdges = 0, bodySteps = 0
        var missing = 0
        var separation: [Float] = [], cosine: [Float] = []
    }

    private func compare(seed: UInt64, far: Bool, steps: Int, into s: inout Stats) {
        var spec = PileScene.spec(seed: seed, far: far)
        spec.grab = nil
        let episode = PileScene.record(spec, steps: steps)
        let narrow = StepContacts.find(spec, episode), probe = ContactProbe.find(spec, episode)
        XCTAssertEqual(probe.steps, narrow.steps)
        XCTAssertEqual(probe.flags, narrow.flags, "the same rows, the same waking")
        let W = StepContacts.pairWidth
        for t in 0..<narrow.steps {
            var probed: [SIMD2<Int32>: Int] = [:]
            for p in Int(probe.pairStarts[t])..<Int(probe.pairStarts[t + 1]) {
                probed[SIMD2(probe.pairBodies[2 * p], probe.pairBodies[2 * p + 1])] = p
                s.probeEdges += probe.pairBodies[2 * p + 1] >= 0 ? 2 : 1
            }
            for p in Int(narrow.pairStarts[t])..<Int(narrow.pairStarts[t + 1]) {
                s.narrowEdges += narrow.pairBodies[2 * p + 1] >= 0 ? 2 : 1
                guard let q = probed[SIMD2(narrow.pairBodies[2 * p], narrow.pairBodies[2 * p + 1])] else {
                    s.missing += 1
                    continue
                }
                let dn = narrow.pairData[p * W], dp = probe.pairData[q * W]
                guard dn < 0, dp < 0 else { continue }
                s.separation.append(abs(dn - dp))
                let nn = SIMD3(narrow.pairData[p * W + 1], narrow.pairData[p * W + 2], narrow.pairData[p * W + 3])
                let np = SIMD3(probe.pairData[q * W + 1], probe.pairData[q * W + 2], probe.pairData[q * W + 3])
                s.cosine.append(dot(nn, np))
            }
            s.bodySteps += narrow.bodyCount
        }
    }

    func testProbePairsCoverTheNarrowPhasesAndAgreeWhereBothTouch() {
        var s = Stats()
        for (seed, far) in [(39 as UInt64, false), (269, false), (129, false), (269, true)] {
            compare(seed: seed, far: far, steps: 120, into: &s)
        }
        XCTAssertEqual(s.missing, 0, "a pair the narrow phase touches that the probe hasn't")
        let sep = s.separation.sorted(), cos = s.cosine.sorted()
        XCTAssertFalse(sep.isEmpty)
        guard !sep.isEmpty else { return }
        func at(_ v: [Float], _ q: Double) -> Float { v[min(Int(Double(v.count) * q), v.count - 1)] }
        print(String(format: "Probe edges: %.2f a body a step (the narrow phase's %.2f); where both overlap (%d pairs), separation off by p50 %.2g p90 %.2g p99 %.2g max %.2g m; normals' cosine p1 %.3f p10 %.3f",
                     Double(s.probeEdges) / Double(s.bodySteps), Double(s.narrowEdges) / Double(s.bodySteps), sep.count,
                     at(sep, 0.5), at(sep, 0.9), at(sep, 0.99), sep.last!, at(cos, 0.01), at(cos, 0.1)))
        XCTAssertLessThan(at(sep, 0.9), 5e-3, "the probe's separation within 5 mm of the narrow phase's deepest (9 pairs in 10)")
        XCTAssertGreaterThan(at(cos, 0.1), 0.9, "the probe's normal the narrow phase's way")
    }

    /// A probe's contacts go to `contacts-probe/`, beside the narrow phase's, and read back the same bits.
    func testProbeContactsHaveTheirOwnFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ContactProbeTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let dataset = try Dataset.create(root: root)
        var spec = PileScene.spec(seed: 39, far: false)
        spec.grab = nil
        let episode = PileScene.record(spec, steps: 4)
        let probe = ContactProbe.find(spec, episode)
        try dataset.writeContacts(probe, seed: 39, source: .probe)
        XCTAssertTrue(dataset.hasContacts(seed: 39, source: .probe))
        XCTAssertFalse(dataset.hasContacts(seed: 39))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("contacts-probe/39.safetensors").path))
        XCTAssertTrue(try dataset.readContacts(seed: 39, source: .probe).sameBits(as: probe))
    }

    /// The probe of a sphere resting on a plane and of two spheres apart is exact.
    func testSpheres() {
        let w = PhysicsWorld(substeps: 16)
        w.addPlane(point: .zero, normal: [0, 1, 0])
        let a = w.addBody(sdf: 0, SDFShape(.sphere(radius: 0.5)), transform: translate([0, 0.49, 0]), instance: 0, density: 1000,
                          friction: 0.5, restitution: 0)
        let b = w.addBody(sdf: 1, SDFShape(.sphere(radius: 0.25)), transform: translate([0.8, 0.49, 0]), instance: 1, density: 1000,
                          friction: 0.5, restitution: 0)
        w.finish()
        let ground = ContactProbe.probeStatic(w, w.bodies[a], w.statics[0])
        XCTAssertEqual(ground.separation, -0.01, accuracy: 1e-5)
        XCTAssertEqual(ground.normal.y, 1, accuracy: 1e-5)
        XCTAssertEqual(ground.overlaps, 1)
        let pair = ContactProbe.probePair(w, w.bodies[a], w.bodies[b])
        XCTAssertEqual(pair.separation, 0.05, accuracy: 1e-5)
        XCTAssertEqual(pair.normal.x, -1, accuracy: 1e-5, "out of B into A")
        XCTAssertEqual(pair.pa.x, 0.5, accuracy: 1e-5)
        XCTAssertEqual(pair.pb.x, 0.55, accuracy: 1e-5)
        XCTAssertEqual(pair.overlaps, 0)
    }
}
