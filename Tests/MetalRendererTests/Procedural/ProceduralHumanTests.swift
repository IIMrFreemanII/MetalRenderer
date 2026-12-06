import simd
import XCTest
@testable import Characters
@testable import EngineCore
@testable import Procedural

final class ProceduralHumanTests: XCTestCase {
    private func joint(_ name: String, in mesh: ProcGeo) throws -> SIMD3<Float> {
        try XCTUnwrap(mesh.detail.vectors3("joint_" + name)?.first, "Missing landmark " + name)
    }

    private func assertNear(_ a: SIMD3<Float>, _ b: SIMD3<Float>,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), 1e-4, file: file, line: line)
    }

    private let cooker = ProcCooker()

    private func asset(_ slug: String) throws -> ProcAsset {
        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        return try XCTUnwrap(ProcStore.read(slug, in: folder))
    }

    private func cook(_ graph: ProcGraph, _ values: [String: ProcParam] = [:]) throws -> ProcGeo {
        let output = try XCTUnwrap(graph.outputNode)
        return try cooker.cook(graph.applying(values), output).get()
    }

    private func assertRobotMaterials(_ mesh: ProcGeo, asset: ProcAsset) throws {
        let materials = try XCTUnwrap(mesh.prims["material"])
        let expected: Set<String> = ["shell", "frame", "alloy", "accent", "optic"]
        XCTAssertEqual(Set((0..<mesh.primCount).map { materials.string($0) }), expected)
        XCTAssertEqual(Set(asset.materials.map(\.name)), expected)
    }

    private func bounds(in mesh: ProcGeo, where includes: (Int) -> Bool) -> AABB {
        var box = AABB()
        for p in 0..<mesh.primCount where includes(p) {
            for i in mesh.primPoints(p) { box.grow(mesh.P[Int(i)]) }
        }
        XCTAssertFalse(box.isEmpty)
        return box
    }

    private func groupBounds(_ name: String, in mesh: ProcGeo) throws -> AABB {
        let members = try XCTUnwrap(mesh.prims.group(name), "Missing group " + name)
        return bounds(in: mesh) { members[$0] }
    }

    func testCompactRobotBatchesEveryFinishedSurfaceOnce() throws {
        let robot = try asset("builder-character")
        let mesh = try cook(robot.graph)
        let material = try XCTUnwrap(mesh.prims["material"])
        func paired(_ parts: [String]) -> [String] {
            ["left", "right"].flatMap { side in parts.map { side + "_" + $0 } }
        }
        let batches: [(finish: String, parts: [String])] = [
            ("shell", ["torso", "head"] + paired(["shin_cover", "forearm"])),
            ("frame", ["pelvis", "chest_panel", "visor"] + paired(["boot", "knee", "shoulder", "elbow", "hand"])),
            ("alloy", ["waist_bearing", "grille_0", "grille_1", "grille_2", "neck"]
                + paired(["ankle", "leg", "arm", "front_jaw", "rear_jaw"])),
            ("accent", ["chin_guard"] + paired(["toe_cap", "thigh"])),
            ("optic", ["status_lamp"] + paired(["optic"]))
        ]
        XCTAssertEqual(robot.materials.map(\.name), batches.map(\.finish))
        XCTAssertEqual(Set(mesh.prims.groupNames), Set(batches.flatMap(\.parts)))

        var nextFace = 0
        for (finish, parts) in batches {
            for part in parts {
                let group = try XCTUnwrap(mesh.prims.group(part), part)
                let source = try XCTUnwrap(robot.graph.named("group_" + part), part)
                let count = try cooker.cook(robot.graph, source.id).get().primCount
                XCTAssertGreaterThan(count, 0, part)
                let faces = group.indices.filter { group[$0] }
                XCTAssertEqual(faces, Array(nextFace..<(nextFace + count)), part)
                XCTAssertTrue(faces.allSatisfy { material.string($0) == finish }, part)
                nextFace += count
            }
        }
        XCTAssertEqual(nextFace, mesh.primCount)
    }

    func testCompactRobotKeepsItsControlsAndAttachments() throws {
        let robot = try asset("builder-character")
        let base = try cook(robot.graph)
        let wide = try cook(robot.graph, ["shoulder_width": .float(1.12)])
        let tall = try cook(robot.graph, ["leg_length": .float(1.22)])
        for resized in [wide, tall] {
            XCTAssertEqual(resized.primCount, base.primCount)
            XCTAssertEqual(resized.prims.groups, base.prims.groups)
            XCTAssertEqual(resized.prims["material"], base.prims["material"])
        }
        for (name, scale) in [("torso", Float(1)), ("chest_panel", 0.62)] {
            let bounds = try groupBounds(name, in: wide)
            XCTAssertEqual(bounds.hi.x - bounds.lo.x, 1.12 * scale, accuracy: 1e-4)
        }
        for side in ["left", "right"] {
            let sign: Float = side == "left" ? -1 : 1
            for part in ["shoulder", "arm", "elbow", "forearm", "hand", "front_jaw", "rear_jaw"] {
                let name = side + "_" + part
                let original = try groupBounds(name, in: base).centroid
                assertNear(try groupBounds(name, in: wide).centroid - original, [sign * 0.2, 0, 0])
                assertNear(try groupBounds(name, in: tall).centroid - original, [0, 0.3, 0])
            }
            let knee = side + "_knee", boot = side + "_boot"
            assertNear(try groupBounds(knee, in: tall).centroid - groupBounds(knee, in: base).centroid, [0, 0.15, 0])
            assertNear(try groupBounds(boot, in: wide).centroid - groupBounds(boot, in: base).centroid,
                       [sign * 0.4 * 0.245, 0, 0])
            XCTAssertEqual(try groupBounds(boot, in: tall).lo.y, 0, accuracy: 1e-4)
            for pose in [base, tall, wide] {
                let ankle = try groupBounds(side + "_ankle", in: pose).centroid
                let kneeCenter = try groupBounds(knee, in: pose).centroid
                let hipY = try groupBounds("pelvis", in: pose).centroid.y
                let shin = try groupBounds(side + "_leg", in: pose)
                let thigh = try groupBounds(side + "_thigh", in: pose)
                let cover = try groupBounds(side + "_shin_cover", in: pose)
                assertNear([shin.centroid.x, shin.lo.y, shin.centroid.z], ankle)
                assertNear([shin.centroid.x, shin.hi.y, shin.centroid.z], kneeCenter)
                assertNear([thigh.centroid.x, thigh.lo.y, thigh.centroid.z], kneeCenter)
                XCTAssertEqual(thigh.hi.y, hipY, accuracy: 1e-4)
                assertNear(cover.centroid, shin.centroid + [0, 0, 0.035])
                XCTAssertEqual(cover.hi.y - cover.lo.y, (shin.hi.y - shin.lo.y) * 0.76, accuracy: 1e-4)
            }
        }
        assertNear(try groupBounds("head", in: tall).centroid - groupBounds("head", in: base).centroid, [0, 0.3, 0])
    }

    func testDetailedRobotProportionsCarryJointsAndArmor() throws {
        let robot = try asset("builder-human")
        let base = try cook(robot.graph)
        let arms = try cook(robot.graph, ["upper_arm_length": .float(1.25), "forearm_length": .float(0.9)])
        let legs = try cook(robot.graph, ["thigh_length": .float(1.2), "shin_length": .float(0.9)])
        try assertRobotMaterials(base, asset: robot)
        let parts = try XCTUnwrap(base.prims["part"])
        XCTAssertEqual(base.bounds.lo.y, 0, accuracy: 1e-4)
        for changed in [arms, legs] {
            XCTAssertEqual(changed.bounds.lo.y, 0, accuracy: 1e-4)
            XCTAssertEqual(changed.P.count, base.P.count)
            XCTAssertTrue(changed.vertexPoint == base.vertexPoint)
            XCTAssertTrue(changed.primStart == base.primStart)
        }

        for side in ["Left", "Right"] {
            let shoulder = side + "Arm", elbow = side + "ForeArm", wrist = side + "Hand"
            let finger = side + "HandMiddle4"
            let upper = try joint(elbow, in: base) - joint(shoulder, in: base)
            let lower = try joint(wrist, in: base) - joint(elbow, in: base)
            XCTAssertGreaterThan(abs(upper.x), 0.1)
            assertNear(try joint(shoulder, in: arms), try joint(shoulder, in: base))
            assertNear(try joint(elbow, in: arms) - joint(shoulder, in: arms), upper * [1.25, 1, 1])
            assertNear(try joint(wrist, in: arms) - joint(elbow, in: arms), lower * [0.9, 1, 1])
            let wristShift = try joint(wrist, in: arms) - joint(wrist, in: base)
            assertNear(try joint(finger, in: arms) - joint(finger, in: base), wristShift)
            // The rigid finger shell follows the wrist without stretching or losing its orientation.
            let fingerPart = side.lowercased() + "_middle"
            let faces = (0..<base.primCount).filter { parts.string($0) == fingerPart }
            XCTAssertFalse(faces.isEmpty, "Missing finger assembly " + fingerPart)
            for face in faces {
                for i in base.primPoints(face) {
                    assertNear(arms.P[Int(i)] - base.P[Int(i)], wristShift)
                }
            }

            let hip = side + "UpLeg", knee = side + "Leg", ankle = side + "Foot"
            let thigh = try joint(knee, in: base) - joint(hip, in: base)
            let shin = try joint(ankle, in: base) - joint(knee, in: base)
            XCTAssertGreaterThan(abs(thigh.y), 0.1)
            assertNear(try joint(knee, in: legs) - joint(hip, in: legs), thigh * [1, 1.2, 1])
            assertNear(try joint(ankle, in: legs) - joint(knee, in: legs), shin * [1, 0.9, 1])
            let toe = side + "ToeBase"
            assertNear(try joint(toe, in: legs) - joint(ankle, in: legs),
                       try joint(toe, in: base) - joint(ankle, in: base))
            assertNear(try joint(elbow, in: legs) - joint(shoulder, in: legs), upper)
        }
        XCTAssertGreaterThan(legs.bounds.hi.y, base.bounds.hi.y + 0.01)

        let resized = try cook(robot.graph, ["head_size": .float(1.2), "hand_size": .float(1.2), "foot_size": .float(1.2)])
        let resizedParts = try XCTUnwrap(resized.prims["part"])
        for part in ["head", "left_hand", "right_foot"] {
            let original = bounds(in: base) { parts.string($0) == part }
            let changed = bounds(in: resized) { resizedParts.string($0) == part }
            XCTAssertGreaterThan(simd_length(changed.hi - changed.lo), simd_length(original.hi - original.lo) * 1.1, part)
        }
    }

    func testLegacyHumanSkinBlendsAcrossTheElbow() throws {
        let builder = ProcMeshBuilder()
        let rest = try builder.node(.humanrest, named: "rig")
        let upper = try rest.then(.attribcreate, named: "upper", params: [
            "name": .string("scale"), "type": .string("vector3"), "group": .string("upper_arms"), "value": .vec4([1, 1, 1, 0])
        ])
        let lower = try upper.then(.attribcreate, named: "lower", params: [
            "name": .string("scale"), "type": .string("vector3"), "group": .string("forearms"), "value": .vec4([1, 1, 1, 0])
        ])
        let skin = try lower.then(.humanskin, named: "skin")
        let base = try cook(builder.build(output: skin))
        try upper.set("value", .vec4([1.25, 1, 1, 0]))
        try lower.set("value", .vec4([0.9, 1, 1, 0]))
        let arms = try cook(builder.build(output: skin))

        // Check a vertex influenced by both bones of the elbow. A rigid jump at that seam
        // can still put the wrist and fingertips at the expected positions.
        let character = try XCTUnwrap(CharacterKit.shared()).base.character
        let upperJoint = try XCTUnwrap(CharacterBase.joint("LeftArm", in: character))
        let foreJoint = try XCTUnwrap(CharacterBase.joint("LeftForeArm", in: character))
        func influences(_ s: GPUSkinVertex) -> [(joint: Int, weight: Float)] {
            let weights = [s.w0, s.w1, s.w2, 1 - s.w0 - s.w1 - s.w2]
            return weights.enumerated().map { i, w in (Int(s.joints >> UInt32(8 * i) & 255), w) }
        }
        let index = try XCTUnwrap(character.skin.firstIndex { skin in
            let active = influences(skin).filter { $0.weight > 0.05 }
            return active.contains { $0.joint == upperJoint } && active.contains { $0.joint == foreJoint }
        })
        var expected = SIMD3<Float>.zero
        for (j, weight) in influences(character.skin[index]) where weight != 0 {
            let name = character.jointNames[j].replacingOccurrences(of: "mixamorig:", with: "")
            let rest = try joint(name, in: base)
            let scaleX: Float = j == upperJoint ? 1.25 : (j == foreJoint ? 0.9 : 1)
            let position = try joint(name, in: arms) + (base.P[index] - rest) * [scaleX, 1, 1]
            expected += position * weight
        }
        assertNear(arms.P[index], expected)
    }

    func testSkinRejectsInvalidRig() throws {
        let cooker = ProcCooker()
        let builder = ProcMeshBuilder()
        let box = try builder.node(.box, named: "box")
        let missing = try box.then(.humanskin, named: "missing_joints")
        func cook(_ part: ProcMeshBuilder.Part) throws {
            let graph = try builder.build(output: part)
            _ = try cooker.cook(graph, XCTUnwrap(graph.outputNode)).get()
        }
        XCTAssertThrowsError(try cook(missing))

        let rig = try builder.node(.humanrest, named: "joints")
        let duplicates = try rig.then(.attribcreate, named: "duplicate_names",
                                      params: ["name": .string("joint"), "type": .string("string"),
                                               "string": .string("Hips")])
        let ambiguous = try duplicates.then(.humanskin, named: "ambiguous")
        XCTAssertThrowsError(try cook(ambiguous))

        let flat = try rig.then(.attribcreate, named: "flat",
                                params: ["name": .string("scale"), "type": .string("vector3"),
                                         "value": .vec4([1, 0, 1, 0])])
        let collapsed = try flat.then(.humanskin, named: "collapsed")
        XCTAssertThrowsError(try cook(collapsed))
    }
}
