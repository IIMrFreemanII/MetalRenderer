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
}
