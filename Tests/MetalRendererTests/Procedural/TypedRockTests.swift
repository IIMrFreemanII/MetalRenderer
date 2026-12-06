import XCTest
import simd
import EngineCore
@testable import Procedural

final class TypedRockTests: XCTestCase {
    private let environment = ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 })

    private func saved(_ slug: String) throws -> ProcAsset {
        try XCTUnwrap(ProcStore.read(slug, in: SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")))
    }

    func testRockShapeAndSizeMatchSavedControls() throws {
        let rock = try saved("rock")
        XCTAssertEqual(rock, try ProcAsset.rock())
        XCTAssertEqual(rock.graph.interface.map(\.name), ["seed", "size"])
        XCTAssertEqual(rock.graph.interface.map(\.value), [.int(0), .float(0.6)])
        XCTAssertEqual(rock.graph.interface.map(\.span), [0...100, 0.1...3])

        // Samples from the default mesh and placements before the builder migration.
        let legacy = try rock.cook(environment: environment).get().rendered
        XCTAssertEqual(legacy.triangleCount, 320)
        let firstVertex = try XCTUnwrap(legacy.positions.first)
        XCTAssertLessThan(simd_distance(firstVertex, [-0.4217565, 0.30296826, 0.09759704]), 1e-5)

        let original = try ProcAsset.rock(seed: 31, size: 1).cook(environment: environment).get().rendered
        let bigger = try ProcAsset.rock(seed: 31, size: 2).cook(environment: environment).get().rendered
        XCTAssertFalse(original.positions.isEmpty)
        XCTAssertEqual(bigger.positions, original.positions.map { $0 * 2 })
        XCTAssertEqual(bigger.indices, original.indices)
        XCTAssertEqual(original.materials.first?.baseColor, [0.3, 0.28, 0.25, 1])
        let other = try ProcAsset.rock(seed: 32, size: 1).cook(environment: environment).get().rendered
        XCTAssertNotEqual(other.positions, original.positions)

        let reference = ProcAssetReference("rock?seed=31&size=2")
        let placed = try rock.cook(rock.values(reference.values), environment: environment).get().rendered
        XCTAssertEqual(placed.positions, bigger.positions)
        XCTAssertEqual(placed.normals, bigger.normals)
        XCTAssertEqual(placed.uvs, bigger.uvs)
        XCTAssertEqual(placed.indices, bigger.indices)
        XCTAssertEqual(placed.triangleMaterial, bigger.triangleMaterial)
        XCTAssertEqual(placed.materials, bigger.materials)
    }

    func testFieldReferencesAndOrderedTransforms() throws {
        let field = try saved("rock-field")
        XCTAssertEqual(field, try ProcAsset.rockField())
        XCTAssertEqual(field.graph.interface.map(\.name), ["count", "seed"])
        XCTAssertEqual(field.graph.interface.map(\.value), [.int(40), .int(2)])
        XCTAssertEqual(field.graph.interface.map(\.span), [0...400, 0...100])
        let defaults = try field.cook(environment: environment).get()
        let transform = try XCTUnwrap(defaults.instances.first).transform
        let firstColumns: [SIMD4<Float>] = [
            [-0.2549595, -0.38482487, -0.7112283, 0], [-0.6631665, -0.32725212, 0.41479695, 0],
            [-0.46275926, 0.6809965, -0.20257841, 0], [0.82892233, 0, 0.86714816, 1],
        ]
        for column in firstColumns.indices {
            XCTAssertLessThan(simd_distance(transform[column], firstColumns[column]), 1e-5)
        }
        for (seed, count) in [(0, 0), (2, 40), (17, 7), (100, 400)] {
            let reference = ProcAssetReference("rock-field?count=\(count)&seed=\(seed)")
            let placed = try field.cook(field.values(reference.values), environment: environment).get()
            let typed = try ProcAsset.rockField(seed: seed, count: count).cook(environment: environment).get()
            XCTAssertEqual(typed.rendered.triangleCount, 0)
            XCTAssertEqual(typed.instances.map(\.asset), Array(repeating: "proc:rock", count: count))
            XCTAssertEqual(typed.instances.map(\.transform), placed.instances.map(\.transform))
        }

        let first = try ProcAsset.rockField(seed: 17, count: 7).cook(environment: environment).get()
        let other = try ProcAsset.rockField(seed: 18, count: 7).cook(environment: environment).get()
        XCTAssertNotEqual(first.instances.map { $0.transform.columns.3 }, other.instances.map { $0.transform.columns.3 })
        let custom = try ProcAsset.rockField(seed: 17, count: 7, rockSeed: 16_777_217, rockSize: 1.6)
            .cook(environment: environment).get()
        XCTAssertEqual(custom.instances.map(\.transform), first.instances.map(\.transform))
        XCTAssertEqual(custom.instances.map(\.asset), Array(repeating: "proc:rock?seed=16777217&size=1.6", count: 7))
        let child = try XCTUnwrap(custom.instances.first)
        let childRef = ProcAssetReference(String(child.asset.dropFirst("proc:".count)))
        let prototype = try saved(childRef.slug)
        let childValues = prototype.values(childRef.values)
        XCTAssertEqual(childValues["seed"], .int(16_777_217))
        XCTAssertEqual(childValues["size"], .float(1.6))
        let resolved = try prototype.cook(childValues, environment: environment).get().rendered
        let authored = try ProcAsset.rock(seed: 16_777_217, size: 1.6).cook(environment: environment).get().rendered
        XCTAssertEqual(resolved.positions, authored.positions)
        XCTAssertEqual(resolved.normals, authored.normals)
        XCTAssertEqual(resolved.uvs, authored.uvs)
        XCTAssertEqual(resolved.indices, authored.indices)
        XCTAssertEqual(resolved.triangleMaterial, authored.triangleMaterial)
        XCTAssertEqual(resolved.materials, authored.materials)
    }

    func testIntegerControlUpdatesAndRejectsForeignOrRetiredHandles() throws {
        let mesh = ProcMeshBuilder()
        let grid = try mesh.grid("ground", size: [4, 2], rows: 2, columns: 2)
        let seed = try mesh.integer("seed", default: 4, span: 0...100)
        let count = try mesh.integer("count", default: 2, span: 0...400)
        let spots = try grid.scattered(count: count, seed: seed, relaxIterations: 0, named: "spots")
        try count.set(7)
        let graph = try mesh.build(output: spots).applying([:])
        let output = try XCTUnwrap(graph.outputNode)
        XCTAssertEqual(try ProcCooker(environment: environment).cook(graph, output).get().pointCount, 7)

        let foreign = try ProcMeshBuilder().integer("other", default: 1, span: 0...10)
        let before = try mesh.build(output: spots)
        XCTAssertThrowsError(try grid.scattered(count: count, seed: foreign, relaxIterations: 0, named: "foreign"))
        var retired: ProcMeshBuilder.IntegerControl?
        XCTAssertThrowsError(try mesh.transaction {
            retired = try mesh.integer("temporary", default: 1, span: 0...10)
            throw ProcGraph.EditError("rollback")
        })
        let stale = try XCTUnwrap(retired)
        XCTAssertThrowsError(try stale.set(2))
        XCTAssertThrowsError(try grid.scattered(count: stale, seed: seed, relaxIterations: 0, named: "stale"))
        XCTAssertEqual(try mesh.build(output: spots), before)
    }
}
