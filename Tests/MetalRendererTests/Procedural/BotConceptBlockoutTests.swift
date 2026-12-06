import EngineCore
import Foundation
import Modeling
import Procedural
import XCTest

final class BotConceptBlockoutTests: XCTestCase {
    private let slug = "botconcept-blockout"
    private let blueprint = Assets.directory.appendingPathComponent("Characters/BotConcept/bot-dimensions.json")

    /// Regeneration is explicit. Normal runs also check that the shipped, inspectable graph matches the blueprint.
    func testShippedBlockoutAndDrawingMesh() throws {
        let elevations = blueprint.deletingLastPathComponent().appendingPathComponent("blockout-elevations.json")
        let recipe = try ProcAsset.botConceptBlockout(blueprint: Data(contentsOf: blueprint),
                                                     elevations: Data(contentsOf: elevations))
        let folder = Assets.directory.appendingPathComponent("Procedural")
        if ProcessInfo.processInfo.environment["PROCEDURAL_DEMO"] == slug {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(recipe).write(to: try XCTUnwrap(ProcStore.url(slug, in: folder)), options: .atomic)
        }
        let asset = try XCTUnwrap(ProcStore.read(slug, in: folder))
        XCTAssertTrue(asset == recipe, "Regenerate the blockout after changing the blueprint or its recipe")
        let graph = asset.graph.applying([:])
        let geo = try ProcCooker(environment: .assets).cook(graph, try XCTUnwrap(graph.outputNode)).get()
        XCTAssertFalse(geo.P.isEmpty)
        guard case let .string(rows, names) = geo.prims["part"] else { return XCTFail("Missing part IDs") }
        let partIDs = Set(rows.map { names[Int($0)] })
        for part in ["crown_shell", "breastplate", "left_thigh_shell", "right_thigh_shell", "left_instep_shell", "right_instep_shell"] {
            XCTAssertTrue(partIDs.contains(part), part)
        }
        let heightControl = try XCTUnwrap(asset.graph.interface.first { $0.name == "height" })
        XCTAssertEqual(heightControl.value, .float(1.8))
        XCTAssertEqual(Set(asset.materials.map(\.name)), Set(["shell", "frame", "alloy", "rubber", "glass", "light"]))
        let knee = try XCTUnwrap(geo.detail.vectors3("joint_LeftLeg")?.first)
        XCTAssertEqual(knee.y, 0.575, accuracy: 0.00001)
        let rightKnee = try XCTUnwrap(geo.detail.vectors3("joint_RightLeg")?.first)
        XCTAssertEqual(rightKnee, SIMD3(-knee.x, knee.y, knee.z))
        let smallGraph = asset.graph.applying(["height": .float(0.9)])
        let small = try ProcCooker(environment: .assets).cook(smallGraph, try XCTUnwrap(smallGraph.outputNode)).get()
        XCTAssertEqual(try XCTUnwrap(small.P.map(\.y).max()), 0.9, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(small.detail.vectors3("joint_LeftLeg")?.first?.y), knee.y / 2, accuracy: 0.00001)
        let ys = geo.P.map(\.y)
        XCTAssertEqual(try XCTUnwrap(ys.min()), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(ys.max()), 1.8, accuracy: 0.001)
        for p in geo.P where !p.x.isFinite || !p.y.isFinite || !p.z.isFinite { XCTFail("Invalid vertex"); break }

        if let path = ProcessInfo.processInfo.environment["BOTCONCEPT_MESH"] {
            let editable = geo.editMesh().mesh
            XCTAssertEqual(editable.faceCount, geo.primCount, "Face IDs must survive triangulation")
            let triangles = TriangleMesh(editable)
            let pivots = Dictionary(uniqueKeysWithValues: geo.detail.names.compactMap { name -> (String, SIMD3<Float>)? in
                guard name.hasPrefix("joint_"), let point = geo.detail.vectors3(name)?.first else { return nil }
                return (String(name.dropFirst(6)), point)
            })
            let export = DrawingMesh(pivots: pivots, positions: triangles.positions, indices: triangles.indices,
                                     triangleParts: triangles.triangleFace.map { names[Int(rows[Int($0)])] })
            try JSONEncoder().encode(export).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private struct DrawingMesh: Encodable {
        let pivots: [String: SIMD3<Float>]
        let positions: [SIMD3<Float>]
        let indices: [UInt32]
        let triangleParts: [String]
    }
}
