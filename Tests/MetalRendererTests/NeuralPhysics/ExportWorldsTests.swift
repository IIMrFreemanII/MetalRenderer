import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// NeuralPhysicsTrainer's `export-worlds`: a world's tables and CPU trace as the file holds them. The trainer is an
/// executable the tests don't link: this runs its dev build (`Tools/build.sh --product NeuralPhysicsTrainer`) and skips
/// when there is none.
final class ExportWorldsTests: XCTestCase {
    private static func words<T>(_ a: [T]) -> [UInt32] { a.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } }

    func testAFixtureWorldsFileMatchesTheWorldAndItsTraceTheSteps() throws {
        let trainer = SourceTree.packageRoot.appendingPathComponent(".build-dev/debug/NeuralPhysicsTrainer")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: trainer.path), "build NeuralPhysicsTrainer first")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-worlds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = Process()
        process.executableURL = trainer
        process.arguments = ["export-worlds", "--fixtures", "--trace", "3", "--to", directory.path]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let spec = PileScene.spec(seed: 269, far: false)
        let world = PileScene.world(spec)
        let (t, metadata) = try SafeTensors.read(directory.appendingPathComponent("classic-269.safetensors"))
        let B = world.bodies.count, S = world.statics.count
        XCTAssertEqual(metadata["bodies"], String(B))
        XCTAssertEqual(metadata["statics"], String(S))
        XCTAssertEqual(t["bodies"]?.shape, [B, 32])
        XCTAssertEqual(t["statics"]?.shape, [S, 32])
        XCTAssertEqual(t["staticBounds"]?.shape, [S, 8])
        XCTAssertEqual(t["params"]?.uint32s, Self.words([world.params]))
        XCTAssertEqual(t["bodies"]?.uint32s, Self.words(world.bodies))
        XCTAssertEqual(t["statics"]?.uint32s, Self.words(world.statics))
        XCTAssertEqual(t["samples"]?.shape, [world.shapeSamples.count, 4])
        XCTAssertEqual(t["shapes"]?.shape, [world.shapes.count, 16])
        let constants = BodyConstants.of(spec, PileScene.world(spec))
        let expected = constants.flatMap { c -> [Float] in
            [c.kind.x, c.kind.y, c.kind.z, c.extents.x, c.extents.y, c.extents.z, c.logMass, c.logMoments.x, c.logMoments.y, c.logMoments.z,
             c.friction, c.restitution, c.radius, 0, 0, 0]
        }
        XCTAssertEqual(t["kinds"]?.shape, [B])
        XCTAssertEqual(t["kinds"]?.int32s.count, B)
        XCTAssertTrue((t["kinds"]?.int32s ?? []).allSatisfy { $0 < 3 })
        XCTAssertEqual(metadata["suite"], "")
        XCTAssertEqual(t["constants"]?.shape, [B, BodyConstants.width])
        XCTAssertEqual((t["constants"]?.floats ?? []).map(\.bitPattern), expected.map(\.bitPattern))
        // (A body's pose, as floats.)
        let pose = Array((t["bodies"]?.uint32s ?? []).prefix(8)).map { Float(bitPattern: $0) }
        XCTAssertEqual(pose[0], world.bodies[0].position.x)
        XCTAssertEqual(simd_length(SIMD4(pose[4], pose[5], pose[6], pose[7])), 1, accuracy: 1e-5)

        // The traced steps are the solver's.
        let T = 3
        var after: [UInt32] = []
        for step in 0..<T {
            PileScene.apply(spec, step: step, to: world)
            world.step()
            after += Self.words(world.bodies)
        }
        XCTAssertEqual(t["trace.after"]?.shape, [T, B, 32])
        XCTAssertTrue(t["trace.after"]?.uint32s == after, "the traced steps differ from step()")
        XCTAssertEqual(Array((t["trace.before"]?.uint32s ?? []).prefix(B * 32)), Self.words(PileScene.world(spec).bodies))
    }

    /// A suite's files: the spec's world, kinds and commands.
    func testSuiteFilesHoldTheSpecsWorldKindsAndCommands() throws {
        let trainer = SourceTree.packageRoot.appendingPathComponent(".build-dev/debug/NeuralPhysicsTrainer")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: trainer.path), "build NeuralPhysicsTrainer first")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-worlds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (suite, seeds) in [("blasts", "404000..404001"), ("heldOut", "402000..402000"), ("big", "403000..403000")] {
            let process = Process()
            process.executableURL = trainer
            process.arguments = ["export-worlds", "--suite", suite, "--seeds", seeds, "--to", directory.path]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, suite)
        }
        let cases: [(String, UInt64)] = [("blasts", 404000), ("blasts", 404001), ("heldOut", 402000), ("big", 403000)]
        for (suite, seed) in cases {
            var spec: PileSpec
            switch suite {
            case "blasts":
                spec = PileScene.spec(seed: seed, far: false, mix: .classic)
                spec.grab = nil
                var rng = SplitMix64(seed: seed ^ 0xB1A5_7000_0000_0000)
                let dx = rng.range(-0.5, 0.5), dz = rng.range(-0.5, 0.5)
                let r = rng.range(1, 2), p = rng.range(3, 8)
                let n = Float(spec.bodies.count)
                let cx = spec.bodies.reduce(Float(0)) { $0 + $1.transform.columns.3.x } / n
                let cz = spec.bodies.reduce(Float(0)) { $0 + $1.transform.columns.3.z } / n
                spec.events = [.blast(step: 300, origin: SIMD3(cx + dx, 0.3, cz + dz), radius: r, push: p)]
            case "heldOut": spec = PileScene.spec(seed: seed, far: false, mix: .heldOut)
            default: spec = PileScene.tiled(PileScene.spec(seed: seed, far: false, mix: .classic), count: 4096)
            }
            let world = PileScene.world(spec)
            let (t, metadata) = try SafeTensors.read(directory.appendingPathComponent("\(suite)-\(seed).safetensors"))
            let B = world.bodies.count
            XCTAssertEqual(metadata["bodies"], String(B), suite)
            XCTAssertEqual(metadata["suite"], suite)
            XCTAssertEqual(t["bodies"]?.shape, [B, 32], suite)
            if suite == "big" { XCTAssertEqual(B, 4096) }
            var kinds: [Int32] = spec.bodies.map { b in
                switch b.shape {
                case .box: return 0
                case .sphere: return 1
                case .cylinder: return 2
                case .capsule: return 3
                case .cone: return 4
                case .torus: return 5
                case .cell: return suite == "heldOut" ? 8 : 6
                case .volume: return suite == "heldOut" ? 9 : 7
                }
            }
            while kinds.count < B { kinds.append(1) }
            XCTAssertEqual(t["kinds"]?.int32s, kinds, suite)
            let constants = BodyConstants.of(spec, world).flatMap { c -> [Float] in
                [c.kind.x, c.kind.y, c.kind.z, c.extents.x, c.extents.y, c.extents.z, c.logMass, c.logMoments.x, c.logMoments.y, c.logMoments.z,
                 c.friction, c.restitution, c.radius, 0, 0, 0]
            }
            XCTAssertEqual((t["constants"]?.floats ?? []).map(\.bitPattern), constants.map(\.bitPattern), suite)
            if suite == "blasts" {
                let events = t["commands.events"]?.floats ?? []
                XCTAssertEqual(t["commands.events"]?.shape, [1, 10])
                if events.count == 10 {
                    XCTAssertEqual(events[0], 300)
                    XCTAssertEqual(events[1], 1)
                    XCTAssertEqual(events[4], 0.3)
                }
                XCTAssertTrue((t["commands.grab"]?.floats ?? [1]).allSatisfy { $0 == 0 })
            }
        }
    }
}
