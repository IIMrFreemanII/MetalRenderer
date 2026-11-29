import XCTest
@testable import NeuralPhysics

/// SafeTensors.swift, Episode.swift and Dataset.swift: files round-trip, a dataset resumes, splits go by seed, and a
/// shard of another pile version is refused.
final class DatasetTests: XCTestCase {
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DatasetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func tinyEpisode(seed: UInt64, version: Int = PileScene.version) -> Episode {
        let steps = 3, bodies = 2
        return Episode(seed: seed, version: version, steps: steps, bodyCount: bodies,
                       state: (0..<((steps + 1) * bodies * Episode.stateWidth)).map { Float($0) * 0.5 - Float(seed) },
                       flags: (0..<((steps + 1) * bodies)).map { UInt32($0 % 3) },
                       grab: (0..<((steps + 1) * Episode.grabWidth)).map { Float($0) })
    }

    func testSafeTensorsRoundTripsEachDType() throws {
        let url = try tempFolder().appendingPathComponent("a.safetensors")
        let floats: [Float] = [1.5, -2, .pi, 0, 1e-30, -.infinity]
        let u32: [UInt32] = [0, 1, .max, 12345]
        let i32: [Int32] = [-5, 0, .max, .min, 7]
        let u64: [UInt64] = [0, 1, .max, 0xDEAD_BEEF_CAFE]
        try SafeTensors.write([
            SafeTensors.Tensor("f", floats, shape: [2, 3]), SafeTensors.Tensor("u", u32, shape: [4]),
            SafeTensors.Tensor("i", i32, shape: [5, 1]), SafeTensors.Tensor("q", u64, shape: [4])
        ], metadata: ["note": "hi"], to: url)
        let (tensors, metadata) = try SafeTensors.read(url)
        XCTAssertEqual(metadata["note"], "hi")
        XCTAssertEqual(tensors["f"]?.shape, [2, 3])
        XCTAssertEqual(tensors["f"]?.floats.map(\.bitPattern), floats.map(\.bitPattern))
        XCTAssertEqual(tensors["u"]?.uint32s, u32)
        XCTAssertEqual(tensors["i"]?.int32s, i32)
        XCTAssertEqual(tensors["i"]?.shape, [5, 1])
        XCTAssertEqual(tensors["q"]?.uint64s, u64)
        XCTAssertEqual(tensors["q"]?.dtype, .u64)
        // The header is padded to 8 bytes, as the format asks.
        let file = try Data(contentsOf: url)
        let length = file.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        XCTAssertEqual(length % 8, 0)
    }

    func testAnEpisodeWritesAndReadsBack() throws {
        let root = try tempFolder().appendingPathComponent("set")
        var dataset = try Dataset.create(root: root)
        let episode = tinyEpisode(seed: 13)
        try dataset.write(episode, far: false, seconds: 1.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("episodes/13.safetensors").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".index.json.tmp").path))
        let reopened = try Dataset.open(root: root)
        XCTAssertEqual(reopened.index.episodes.count, 1)
        XCTAssertEqual(reopened.index.episodes[0].bodies, 2)
        XCTAssertEqual(reopened.index.pileVersion, PileScene.version)
        XCTAssertTrue(try reopened.read(seed: 13).sameBits(as: episode))
    }

    func testResumingSkipsSeedsAlreadyThere() throws {
        let root = try tempFolder().appendingPathComponent("set")
        var dataset = try Dataset.create(root: root)
        for seed in [0, 1, 2] as [UInt64] { try dataset.write(tinyEpisode(seed: seed), far: false, seconds: 0) }
        var again = try Dataset.create(root: root)   // (an existing dataset opens)
        XCTAssertEqual(again.seeds(), [0, 1, 2])
        let wanted: [UInt64] = Array(0..<5)
        let todo = wanted.filter { !again.contains(seed: $0) }
        XCTAssertEqual(todo, [3, 4])
        for seed in todo { try again.write(tinyEpisode(seed: seed), far: false, seconds: 0) }
        XCTAssertEqual(try Dataset.open(root: root).seeds(), [0, 1, 2, 3, 4])
    }

    func testSplitsGoBySeed() throws {
        let root = try tempFolder().appendingPathComponent("set")
        var dataset = try Dataset.create(root: root)
        for seed in 0..<20 as Range<UInt64> { try dataset.write(tinyEpisode(seed: seed), far: seed >= 18, seconds: 0) }
        XCTAssertEqual(dataset.seeds(split: .train), [0, 1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17])
        // (The far episodes are a test set of their own: no split of the usual ones holds them, whatever their seed.)
        XCTAssertEqual(dataset.seeds(split: .val), [8])
        XCTAssertEqual(dataset.seeds(split: .test), [9])
        XCTAssertEqual(dataset.seeds(far: true), [18, 19])
        XCTAssertEqual(dataset.seeds(split: .val, far: nil), [8, 18])
        XCTAssertEqual(dataset.index.episodes.filter(\.far).map(\.seed), [18, 19])
    }

    func testAnotherPileVersionIsRefused() throws {
        let root = try tempFolder().appendingPathComponent("set")
        var dataset = try Dataset.create(root: root)
        try dataset.write(tinyEpisode(seed: 4, version: PileScene.version + 1), far: false, seconds: 0)
        XCTAssertThrowsError(try dataset.read(seed: 4)) { error in
            XCTAssertTrue("\(error)".contains("pileVersion \(PileScene.version + 1)"), "\(error)")
        }
    }

    func testARecordedEpisodeRoundTrips() throws {
        var spec = PileScene.spec(seed: 3, far: false)
        spec.bodies = Array(spec.bodies.prefix(6))
        spec.grab = nil
        spec.events = []
        let episode = PileScene.record(spec, steps: 5)
        XCTAssertEqual(episode.state.count, 6 * 6 * Episode.stateWidth)
        let root = try tempFolder().appendingPathComponent("set")
        var dataset = try Dataset.create(root: root)
        try dataset.write(episode, far: false, seconds: 0)
        XCTAssertTrue(try dataset.read(seed: 3).sameBits(as: episode))
    }
}
