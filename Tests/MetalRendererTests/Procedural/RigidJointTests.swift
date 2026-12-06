import simd
import XCTest
@testable import Procedural

final class RigidJointTests: XCTestCase {
    private func assembly() -> ProcGeo {
        var g = ProcGeo(P: [[1, 1, 0], [1, 2, 0], [2, 1, 0], [2, 2, 0],
                            [5, 1, 0], [5, 2, 0], [6, 1, 0],
                            [1, 2, 0], [1, 3, 0], [2, 2, 0]],
                        prims: [[0, 1, 2], [2, 1, 3], [4, 5, 6], [7, 8, 9]])
        g.prims.set("bone", .string([1, 1, 2, 3], table: ["", "Link", "Base", "Tip"]))
        g.points.set("N", .vector3(Array(repeating: [0, 0, 1], count: g.pointCount)))
        g.detail.set("joint_Link", .vector3([[1, 1, 0]]))
        g.detail.set("joint_Tip", .vector3([[1, 2, 0]]))
        g.detail.set("joint_Base", .vector3([[5, 1, 0]]))
        return g
    }

    private func turn(_ g: ProcGeo, _ angles: SIMD3<Float>, joint: String = "Link", owners: String = "Link Tip") throws -> ProcGeo {
        let n = ProcNode(.rigidjoint, id: "turn", params: [
            "joint": .string(joint), "owners": .string(owners), "rotate": .vec3(angles)])
        var c = ProcCook(node: n, inputs: [g], environment: ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 }))
        return try n.kind.cook(&c)
    }

    func testTurnsSharedPointsNormalsAndDescendantPivotsOnce() throws {
        let g = assembly(), posed = try turn(g, [90, 0, 90])
        XCTAssertEqual(try turn(g, .zero), g)
        XCTAssertLessThan(simd_distance(posed.P[1], [1, 1, 1]), 1e-5)
        XCTAssertLessThan(simd_distance(posed.P[2], [1, 2, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(try XCTUnwrap(posed.points.vectors3("N"))[1], [1, 0, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(try XCTUnwrap(posed.detail.vectors3("joint_Tip")?.first), posed.P[1]), 1e-6)
        XCTAssertEqual(posed.P[4..<7], g.P[4..<7])
        XCTAssertEqual(posed.detail["joint_Base"], g.detail["joint_Base"])
        XCTAssertEqual(posed.detail["joint_Link"], g.detail["joint_Link"])
        XCTAssertEqual(posed.prims, g.prims)
    }

    func testParentCarriesChildTurnAndCoincidentMountingSurfaces() throws {
        let bentTip = try turn(assembly(), [90, 0, 0], joint: "Tip", owners: "Tip")
        let assembled = try turn(bentTip, [0, 0, 90])
        XCTAssertLessThan(simd_distance(assembled.P[8], [0, 1, 1]), 1e-5)
        XCTAssertLessThan(simd_distance(assembled.P[1], assembled.P[7]), 1e-6)
        XCTAssertLessThan(simd_distance(assembled.P[7], try XCTUnwrap(assembled.detail.vectors3("joint_Tip")?.first)), 1e-6)
    }

    func testRejectsMissingPivotsInvalidAnglesAndAmbiguousOwnership() throws {
        let g = assembly()
        XCTAssertThrowsError(try turn(g, .zero, owners: "Link Missing"))
        XCTAssertThrowsError(try turn(g, .zero, owners: "Tip"))
        XCTAssertThrowsError(try turn(g, [.nan, 0, 0]))
        var ambiguous = g
        ambiguous.prims.set("bone", .string([1, 2, 2, 3], table: ["", "Link", "Base", "Tip"]))
        XCTAssertThrowsError(try turn(ambiguous, [0, 0, 10]))
    }
}
