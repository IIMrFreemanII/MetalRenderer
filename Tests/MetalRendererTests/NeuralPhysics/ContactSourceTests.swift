import XCTest
import simd
import MLX
import MLXNN
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// A run's contact source (`ContactSource`: the narrow phase's edges or the probe's) carried by the weights file, the
/// surrogate and the rollout's tracks.
final class ContactSourceTests: XCTestCase {
    /// A network the tests never call.
    private final class Unused: SurrogateNetwork {
        func callAsFunction(_ g: GraphTensors) -> MLXArray { fatalError("not called") }
    }

    private func tempURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ContactSourceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("net.safetensors")
    }

    func testWeightsFileKeepsTheContactSource() throws {
        let net = ContactGNN(width: 32, rounds: 1)
        eval(net)
        let config = try JSONEncoder().encode(ContactGNN.Config(width: 32, rounds: 1))
        let normaliser = try JSONEncoder().encode(Normaliser.identity)

        let probeURL = try tempURL()
        try SurrogateFile.save(net, kind: .gnn, config: config, normaliser: normaliser, contacts: .probe, to: probeURL)
        XCTAssertEqual(try Surrogate(url: probeURL).contacts, .probe)

        let defaultURL = try tempURL()
        try SurrogateFile.save(net, kind: .gnn, config: config, normaliser: normaliser, to: defaultURL)
        XCTAssertEqual(try Surrogate(url: defaultURL).contacts, .narrow)

        // A file made before the key existed: the metadata without "contacts", written again.
        let oldURL = try tempURL()
        var (arrays, metadata) = try loadArraysAndMetadata(url: probeURL)
        XCTAssertNotNil(metadata.removeValue(forKey: "contacts"))
        try MLX.save(arrays: arrays, metadata: metadata, url: oldURL)
        XCTAssertEqual(try Surrogate(url: oldURL).contacts, .narrow)

        // The test init, and the copies that step differently, keep it.
        let s = Surrogate(net, kind: .gnn, normaliser: .identity, contacts: .probe)
        XCTAssertEqual(s.contacts, .probe)
        XCTAssertEqual(s.steppingTheModule().contacts, .probe)
        XCTAssertEqual(s.stepping(in: .float16).contacts, .probe)
        XCTAssertEqual(Surrogate(net, kind: .gnn, normaliser: .identity).contacts, .narrow)
    }

    func testAProbeRolloutTakesProbeEdges() {
        var spec = PileScene.spec(seed: 39, far: false)
        spec.grab = nil
        let episode = PileScene.record(spec, steps: 30)
        let row = 20
        var windows: [ContactSource: StepContacts] = [:]
        var expected: [ContactSource: StepContacts] = [:]
        for source in ContactSource.allCases {
            let world = PileScene.world(spec)
            let rollout = Rollout(network: Unused(), normaliser: .identity, contacts: source)
            XCTAssertEqual(rollout.contacts, source)
            let constants = BodyConstants.of(spec, world)
            let k = rollout.add(spec: spec, world: world, constants: constants, episode: episode, motion: EpisodeMotion(episode), row: row)
            XCTAssertEqual(rollout.tracks[k].contacts, source)
            rollout.begin([k])
            windows[source] = rollout.tracks[k].window.contacts
            // The same world, its step's start already run: the source's own function over it.
            var found = StepContacts(bodyCount: episode.bodyCount)
            switch source {
            case .narrow: found.append(world)
            case .probe: ContactProbe.append(world, to: &found)
            }
            expected[source] = found
        }
        for source in ContactSource.allCases {
            let window = windows[source]!, found = expected[source]!
            XCTAssertGreaterThan(found.pairBodies.count, 0, "\(source): the pile has pairs at row \(row)")
            XCTAssertEqual(window.pairStarts, [0, 0, 0, found.pairStarts[1]], "\(source): the step's pairs are step 2's")
            XCTAssertEqual(window.pairBodies, found.pairBodies, "\(source)")
            XCTAssertEqual(window.pairData.map(\.bitPattern), found.pairData.map(\.bitPattern), "\(source)")
        }
        // The probe lists pairs that don't touch, so more of them than the narrow phase.
        XCTAssertGreaterThan(windows[.probe]!.pairBodies.count, windows[.narrow]!.pairBodies.count)
    }
}
