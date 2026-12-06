import Foundation
import XCTest
@testable import EngineCore
@testable import Procedural

final class TypedSolidBuilderTests: XCTestCase {
    private let cooker = ProcCooker(environment: ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 }))

    /// Inspect the finished Boolean surface. A vertical ray through the bore misses both faces.
    /// Rays just inside either face find the cylindrical wall at the requested radius.
    private func assertCut(_ graph: ProcGraph, thickness: Float, diameter: Float,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let output = try XCTUnwrap(graph.outputNode, file: file, line: line)
        let geometry = try cooker.cook(graph, output).get()
        let faces = ScatterNodes.triangles(geometry)
        let surface = ScatterNodes.TriangleBVH(faces)
        var stack: [Int32] = []
        func distance(from origin: SIMD3<Float>, along direction: SIMD3<Float>) -> Float? {
            surface.cast(origin, direction, faces, both: false, stack: &stack)?.0
        }

        XCTAssertEqual(geometry.bounds.lo.y, -thickness / 2, accuracy: 1e-5, file: file, line: line)
        XCTAssertEqual(geometry.bounds.hi.y, thickness / 2, accuracy: 1e-5, file: file, line: line)
        XCTAssertNil(distance(from: [0.017, 2, 0.013], along: [0, -1, 0]), file: file, line: line)
        let top = try XCTUnwrap(distance(from: [0.8, 2, 0.1], along: [0, -1, 0]), file: file, line: line)
        XCTAssertEqual(top, 2 - thickness / 2, accuracy: 1e-5, file: file, line: line)
        for y in [-0.45 * thickness, 0.45 * thickness] {
            let radius = try XCTUnwrap(distance(from: [0, y, 0.001], along: [1, 0, 0]), file: file, line: line)
            XCTAssertEqual(radius, diameter / 2, accuracy: 0.001, file: file, line: line)
        }
    }

    func testControlsRecookTheThroughHoleIndependently() throws {
        let mesh = ProcMeshBuilder()
        let thickness = try mesh.scalar("thickness", default: 0.35, span: 0.1...0.8)
        let diameter = try mesh.scalar("bore_diameter", default: 0.55, span: 0.2...1.0)
        let plate = try mesh.box("plate", width: 2, height: thickness, depth: 1.4)
        let bore = try mesh.cylinder("bore", radius: diameter / 2, height: thickness + 0.2)
        let drilled = try plate.subtracting(bore, named: "drill_plate")
        let original = try mesh.build(output: drilled)
        try assertCut(original, thickness: 0.35, diameter: 0.55)

        try thickness.set(0.8)
        try assertCut(mesh.build(output: drilled), thickness: 0.8, diameter: 0.55)
        try diameter.set(0.9)
        try assertCut(mesh.build(output: drilled), thickness: 0.8, diameter: 0.9)

        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        let loaded = try XCTUnwrap(ProcStore.read("builder-solid", in: folder))
        XCTAssertEqual(loaded.graph, original)
        try assertCut(loaded.graph, thickness: 0.35, diameter: 0.55)
        let instance = loaded.graph.applying(["thickness": .float(0.7), "bore_diameter": .float(0.3)])
        try assertCut(instance, thickness: 0.7, diameter: 0.3)
    }

    func testComposedDimensionsKeepSwiftGroupingAndControlNames() throws {
        let mesh = ProcMeshBuilder()
        let width = try mesh.scalar(#"panel "A"\width"#, default: 5)
        let box = try mesh.box("box", width: (width - 1) * (width + 1) / 3, height: 1, depth: 1)
        func cookedWidth() throws -> Float {
            let graph = try mesh.build(output: box)
            let output = try XCTUnwrap(graph.outputNode)
            let bounds = try cooker.cook(graph, output).get().bounds
            return bounds.hi.x - bounds.lo.x
        }
        XCTAssertEqual(try cookedWidth(), 8, accuracy: 1e-5)
        try width.set(2)
        XCTAssertEqual(try cookedWidth(), 1, accuracy: 1e-5)
    }

    func testPrimitiveReferencesFollowParentEditsThroughAChain() throws {
        let mesh = ProcMeshBuilder()
        let base = try mesh.box("base", width: 1, height: 2, depth: 1, center: .init(1, 2, 3))
        let link = try mesh.taperedCylinder("link", topRadius: 0.2, bottomRadius: 0.3, height: base.height,
                                            center: .init(base.center.x, base.center.y + base.height, base.center.z))
        let joint = try mesh.ellipsoid("joint", radii: .init(0.2, 0.2, 0.2),
                                       center: .init(link.center.x, link.center.y + link.height / 2, link.center.z))
        func checkJoint(at expected: SIMD3<Float>, line: UInt = #line) throws {
            let graph = try mesh.build(output: joint)
            let output = try XCTUnwrap(graph.outputNode)
            let bounds = try cooker.cook(graph, output).get().bounds
            XCTAssertEqual(bounds.centroid.x, expected.x, accuracy: 1e-5, line: line)
            XCTAssertEqual(bounds.centroid.y, expected.y, accuracy: 1e-5, line: line)
            XCTAssertEqual(bounds.centroid.z, expected.z, accuracy: 1e-5, line: line)
        }
        try checkJoint(at: [1, 5, 3])
        try base.set("size", .vec3([1, 4, 1]))
        try base.set("t", .vec3([-2, 1, 4]))
        try checkJoint(at: [-2, 7, 4])
    }

    func testForeignOperandsLeaveTheBuilderIntact() throws {
        let mesh = ProcMeshBuilder(), other = ProcMeshBuilder()
        let local = try mesh.scalar("width", default: 1)
        let foreign = try other.scalar("width", default: 3)
        let box = try mesh.box("box", width: local, height: 1, depth: 1)
        let before = try mesh.build(output: box)
        XCTAssertThrowsError(try mesh.box("foreign", width: 1, height: foreign, depth: 1))
        XCTAssertThrowsError(try mesh.cylinder("mixed", radius: (local + foreign) / 2, height: 2))
        let cutter = try other.cylinder("cutter", radius: 1, height: foreign)
        XCTAssertThrowsError(try mesh.box("foreign_center", width: 1, height: 1, depth: 1, center: cutter.center))
        XCTAssertThrowsError(try mesh.cylinder("foreign_height", radius: 1, height: cutter.height))
        XCTAssertThrowsError(try box.subtracting(cutter, named: "cut"))
        XCTAssertEqual(try mesh.build(output: box), before)
    }
}
