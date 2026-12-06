import simd
import XCTest
import EngineCore
import Procedural

final class TypedHumanoidBuilderTests: XCTestCase {
    private func graph(_ proportions: HumanoidProportions = .init()) throws -> ProcGraph {
        let builder = ProcMeshBuilder()
        return try builder.build(output: builder.humanoidRobot(proportions))
    }

    private func geometry(_ proportions: HumanoidProportions) throws -> ProcGeo {
        let graph = try graph(proportions)
        return try ProcCooker().cook(graph, XCTUnwrap(graph.outputNode)).get()
    }

    private func joint(_ name: String, in mesh: ProcGeo) throws -> SIMD3<Float> {
        try XCTUnwrap(mesh.detail.vectors3("joint_" + name)?.first, "Missing joint " + name)
    }

    private func assertNear(_ a: SIMD3<Float>, _ b: SIMD3<Float>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), 1e-4, file: file, line: line)
    }

    func testDefaultGraphMatchesBundledRobot() throws {
        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        let bundled = try XCTUnwrap(ProcStore.read("builder-human", in: folder))
        XCTAssertEqual(try graph(), bundled.graph)
    }

    func testAttachingForearmAndChangingEitherSegmentCarriesDescendants() throws {
        let upperArm = HumanoidProportions.UpperArm(length: 1.25)
        var upperOnly = HumanoidProportions()
        upperOnly.upperArm = upperArm
        var both = upperOnly
        both.upperArm = upperArm.attaching(forearm: .init(length: 0.8))
        XCTAssertEqual(upperArm.forearm.length, 1)
        XCTAssertEqual(upperOnly.upperArm.forearm.length, 1)

        let original = try geometry(.init())
        let longer = try geometry(upperOnly)
        let fitted = try geometry(both)
        for mesh in [longer, fitted] {
            assertNear(try joint("Hips", in: mesh), try joint("Hips", in: original))
        }
        for side in ["Left", "Right"] {
            let arm = side + "Arm", elbow = side + "ForeArm", wrist = side + "Hand"
            let finger = side + "HandMiddle4"
            let start = try joint(arm, in: original)
            let upper = try joint(elbow, in: original) - start
            let forearm = try joint(wrist, in: original) - joint(elbow, in: original)
            let hand = try joint(finger, in: original) - joint(wrist, in: original)
            let end = start + upper * [1.25, 1, 1]
            for (mesh, forearmScale) in [(longer, Float(1)), (fitted, 0.8)] {
                let wristPosition = end + forearm * SIMD3(forearmScale, 1, 1)
                assertNear(try joint(arm, in: mesh), start)
                assertNear(try joint(elbow, in: mesh), end)
                assertNear(try joint(wrist, in: mesh), wristPosition)
                assertNear(try joint(finger, in: mesh), wristPosition + hand)
            }
        }
    }

    func testWholeRobotChainsPropagateOffsetsAndScaleTerminalMeshes() throws {
        let arm = HumanoidProportions.UpperArm(length: 1.2)
            .attaching(forearm: .init(length: 0.94))
            .attaching(hand: .init(size: 1.14))
        let leg = HumanoidProportions.Thigh(length: 0.91)
            .attaching(shin: .init(length: 1.18))
            .attaching(foot: .init(size: 1.24))
        let torso = HumanoidProportions.Torso(length: 1.12)
            .attaching(neck: .init(length: 0.85).attaching(head: .init(size: 1.08)))
            .attaching(shoulders: .init(width: 1.06).attaching(upperArm: arm))
        var p = HumanoidProportions()
        p.pelvis = .init(width: 1.16).attaching(torso: torso).attaching(thigh: leg)

        let rest = try geometry(.init())
        let fitted = try geometry(p)
        XCTAssertEqual(fitted.bounds.lo.y, 0, accuracy: 1e-4)
        XCTAssertTrue(fitted.vertexPoint == rest.vertexPoint)
        // Compare offsets about each pivot so planting the larger feet shifts the whole
        // skeleton without affecting the expected segment lengths.
        func check(_ parent: String, _ child: String, _ scale: SIMD3<Float>) throws {
            let original = try joint(child, in: rest) - joint(parent, in: rest)
            assertNear(try joint(child, in: fitted) - joint(parent, in: fitted), original * scale)
        }
        try check("Spine", "Spine1", [1, 1.12, 1])
        try check("Neck", "Head", [1, 0.85, 1])
        try check("Head", "HeadTop_End", .init(repeating: 1.08))
        let parts = try XCTUnwrap(rest.prims["part"])
        for side in ["Left", "Right"] {
            try check("Hips", side + "UpLeg", [1.16, 1, 1])
            try check(side + "Shoulder", side + "Arm", [1.06, 1, 1])
            try check(side + "Arm", side + "ForeArm", [1.2, 1, 1])
            try check(side + "ForeArm", side + "Hand", [0.94, 1, 1])
            try check(side + "Hand", side + "HandMiddle4", .init(repeating: 1.14))
            try check(side + "UpLeg", side + "Leg", [1, 0.91, 1])
            try check(side + "Leg", side + "Foot", [1, 1.18, 1])
            try check(side + "Foot", side + "Toe_End", .init(repeating: 1.24))

            // Each terminal housing scales around its new wrist or ankle pivot.
            for (part, landmark, size) in [("hand", "Hand", Float(1.14)), ("foot", "Foot", 1.24)] {
                let name = side.lowercased() + "_" + part
                let faces = (0..<rest.primCount).filter { parts.string($0) == name }
                XCTAssertFalse(faces.isEmpty)
                let oldPivot = try joint(side + landmark, in: rest)
                let newPivot = try joint(side + landmark, in: fitted)
                for face in faces {
                    for point in rest.primPoints(face) {
                        let i = Int(point)
                        assertNear(fitted.P[i] - newPivot, (rest.P[i] - oldPivot) * size)
                    }
                }
            }
        }
    }

    func testLegacyAndNestedLimbEditsUseTheSameProportions() throws {
        var p = HumanoidProportions()
        p.upperArm = .init(length: 1.2).attaching(forearm: .init(length: 0.88).attaching(hand: .init(size: 1.17)))
        p.thigh = .init(length: 1.14).attaching(shin: .init(length: 0.92).attaching(foot: .init(size: 1.23)))
        let original = p
        XCTAssertEqual(p.handSize, 1.17)
        XCTAssertEqual(p.thighLength, 1.14)
        XCTAssertEqual(p.shinLength, 0.92)
        XCTAssertEqual(p.footSize, 1.23)

        // An instance edit may use both spellings. All omitted proportions keep their
        // authored values, and changing the copy leaves the original attachment tree intact.
        let asset = ProcAsset(name: "Robot", graph: try graph(p))
        let variant = try asset.cookHumanoid {
            $0.pelvis.thigh.shin.length = 1.08
            $0.handSize = 0.96
        }
        p.shinLength = 1.08
        p.upperArm.forearm.hand.size = 0.96
        XCTAssertEqual(p.pelvis.thigh.shin.length, 1.08)
        XCTAssertEqual(original.pelvis.torso.shoulders.upperArm.forearm.hand.size, 1.17)
        XCTAssertEqual(original.thigh.shin.length, 0.92)
        let expected = try ProcAsset(name: "Expected", graph: graph(p)).cook([:]).get()
        XCTAssertTrue(variant.rendered.positions == expected.rendered.positions)
    }

    func testTypedCookStartsFromAuthoredProportionsAndLeavesAssetReusable() throws {
        var proportions = HumanoidProportions()
        proportions.upperArm = .init(length: 1.55) // Positive scales outside the UI slider are valid.
        proportions.headSize = 0.9
        let asset = ProcAsset(name: "Robot", graph: try graph(proportions))
        let original = try asset.cookHumanoid { _ in }.rendered
        let variant = try asset.cookHumanoid { $0.upperArm.forearm.length = 1.2 }.rendered
        proportions.upperArm.forearm.length = 1.2
        let expected = try ProcAsset(name: "Variant", graph: graph(proportions)).cook([:]).get().rendered
        XCTAssertTrue(variant.positions == expected.positions)
        XCTAssertTrue(variant.indices == original.indices)
        XCTAssertFalse(variant.positions == original.positions)
        XCTAssertTrue(try asset.cookHumanoid { _ in }.rendered.positions == original.positions)
    }

    func testInvalidProportionsAndConflictsPreserveTheGraph() throws {
        let builder = ProcMeshBuilder()
        let root = try builder.node(.box, named: "box")
        let before = try builder.build(output: root)
        for invalid in [Float.zero, -1, .infinity, .nan] {
            var p = HumanoidProportions()
            p.upperArm.forearm.length = invalid
            XCTAssertThrowsError(try builder.humanoidRobot(p))
            XCTAssertEqual(try builder.build(output: root), before)
        }

        let asset = ProcAsset(name: "Robot", graph: try graph())
        XCTAssertThrowsError(try asset.cookHumanoid { $0.upperArm.length = .nan })
        let box = ProcAsset(name: "Box", graph: before)
        XCTAssertThrowsError(try box.cookHumanoid { $0.upperArm.length = 1.1 })

        try builder.control("foot_size", value: .float(1))
        let withConflict = try builder.build(output: root)
        XCTAssertThrowsError(try builder.humanoidRobot())
        XCTAssertEqual(try builder.build(output: root), withConflict)
    }
}
