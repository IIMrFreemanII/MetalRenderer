import Foundation
import simd
import XCTest
import EngineCore
import Procedural

final class AsymmetricRobotTests: XCTestCase {
    private func asset(_ proportions: HumanoidProportions = .init()) throws -> ProcAsset {
        let builder = ProcMeshBuilder()
        return try ProcAsset(name: "Robot", graph: builder.build(output: builder.humanoidRobot(proportions)))
    }

    private func geometry(_ proportions: HumanoidProportions = .init()) throws -> ProcGeo {
        let graph = try asset(proportions).graph
        return try ProcCooker().cook(graph, XCTUnwrap(graph.outputNode)).get()
    }

    private func joint(_ name: String, _ geo: ProcGeo) throws -> SIMD3<Float> {
        try XCTUnwrap(geo.detail.vectors3("joint_" + name)?.first, "Missing joint " + name)
    }

    private func checkSegment(_ from: String, _ to: String, scale: SIMD3<Float>,
                              rest: ProcGeo, fitted: ProcGeo, file: StaticString = #filePath, line: UInt = #line) throws {
        let original = try joint(to, rest) - joint(from, rest)
        let actual = try joint(to, fitted) - joint(from, fitted)
        XCTAssertLessThan(simd_distance(actual, original * scale), 1e-4, from + " to " + to, file: file, line: line)
    }

    func testRightForearmCarriesLargerHandAndLeavesLeftArmAlone() throws {
        var p = HumanoidProportions()
        p.right.upperArm = .init().attaching(forearm: .init(length: 1.32)).attaching(hand: .init(size: 1.23))
        let rest = try geometry(), fitted = try geometry(p)
        XCTAssertTrue(fitted.vertexPoint == rest.vertexPoint)
        for name in ["LeftArm", "LeftForeArm", "LeftHand", "LeftHandMiddle4", "RightArm", "RightForeArm"] {
            XCTAssertEqual(try joint(name, fitted), try joint(name, rest), name)
        }
        try checkSegment("RightForeArm", "RightHand", scale: [1.32, 1, 1], rest: rest, fitted: fitted)
        for digit in ["Thumb", "Index", "Middle", "Ring", "Pinky"] {
            try checkSegment("RightHand", "RightHand" + digit + "4", scale: .init(repeating: 1.23), rest: rest, fitted: fitted)
        }
        let oldWrist = try joint("RightHand", rest), wrist = try joint("RightHand", fitted)
        let parts = try XCTUnwrap(rest.prims["part"])
        var rightHandFaces = 0, leftFaces = 0
        for face in 0..<rest.primCount {
            let part = parts.string(face)
            if part.hasPrefix("left_") {
                leftFaces += 1
                for v in rest.primPoints(face) { XCTAssertEqual(fitted.P[Int(v)], rest.P[Int(v)]) }
            } else if part == "right_hand" {
                rightHandFaces += 1
                for v in rest.primPoints(face) {
                    let expected = wrist + (rest.P[Int(v)] - oldWrist) * 1.23
                    XCTAssertLessThan(simd_distance(fitted.P[Int(v)], expected), 1e-4)
                }
            }
        }
        XCTAssertGreaterThan(leftFaces, 0)
        XCTAssertGreaterThan(rightHandFaces, 0)
    }

    func testEachLegUsesItsOwnScalesAfterGrounding() throws {
        var p = HumanoidProportions()
        p.thigh = .init(length: 1.05).attaching(shin: .init(length: 0.93)).attaching(foot: .init(size: 1.08))
        p.left.thigh.length = 1.24
        p.right.thigh.shin.length = 1.14
        p.left.thigh.shin.foot.size = 0.85
        p.left.shoulderWidth = 1.13
        p.right.upperArm.length = 0.88
        let rest = try geometry(), fitted = try geometry(p)
        XCTAssertEqual(fitted.bounds.lo.y, 0, accuracy: 1e-4)
        for side in ["Left", "Right"] {
            let left = side == "Left"
            try checkSegment(side + "UpLeg", side + "Leg", scale: [1, left ? 1.24 : 1.05, 1], rest: rest, fitted: fitted)
            try checkSegment(side + "Leg", side + "Foot", scale: [1, left ? 0.93 : 1.14, 1], rest: rest, fitted: fitted)
            try checkSegment(side + "Foot", side + "Toe_End", scale: .init(repeating: left ? 0.85 : 1.08), rest: rest, fitted: fitted)
            try checkSegment(side + "Shoulder", side + "Arm", scale: [left ? 1.13 : 1, 1, 1], rest: rest, fitted: fitted)
            try checkSegment(side + "Arm", side + "ForeArm", scale: [left ? 1 : 0.88, 1, 1], rest: rest, fitted: fitted)
        }
    }

    func testFieldOverridesInheritResetAndRoundTripThroughSavedAssets() throws {
        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        let shipped = try XCTUnwrap(ProcStore.read("builder-human", in: folder))
        var p = HumanoidProportions()
        p.right.upperArm.forearm.length = 1.27
        p.upperArm.forearm.length = 1.12
        p.handSize = 1.08
        XCTAssertEqual(p.right.upperArm.forearm.length, 1.27)
        XCTAssertEqual(p.left.upperArm.forearm.length, 1.12)
        XCTAssertEqual(p.right.upperArm.forearm.hand.size, 1.08)

        // An unrelated edit on the right must keep its length override even when the shared
        // length happens to match at the moment of that edit.
        var copy = p
        copy.upperArm.forearm.length = 1.27
        copy.right.thigh.length = 1.15
        copy.upperArm.forearm.length = 0.92
        XCTAssertEqual(copy.right.upperArm.forearm.length, 1.27)
        XCTAssertEqual(copy.left.upperArm.forearm.length, 0.92)

        let asymmetric = try asset(p)
        let decoded = try JSONDecoder().decode(ProcAsset.self, from: JSONEncoder().encode(asymmetric))
        let resetAll = try decoded.cookHumanoid { $0 = HumanoidProportions() }
        XCTAssertTrue(try resetAll.rendered.positions == shipped.cook([:]).get().rendered.positions)
        let variant = try decoded.cookHumanoid { $0.left.upperArm.forearm.hand.size = 1.19 }
        let legacyVariant = try shipped.cookHumanoid {
            $0.upperArm.forearm.length = 1.12
            $0.right.upperArm.forearm.length = 1.27
            $0.handSize = 1.08
            $0.left.upperArm.forearm.hand.size = 1.19
        }
        XCTAssertTrue(variant.rendered.positions == legacyVariant.rendered.positions)
        let original = try decoded.cook([:]).get()
        XCTAssertFalse(original.rendered.positions == variant.rendered.positions)
        XCTAssertTrue(try decoded.cookHumanoid { _ in }.rendered.positions == original.rendered.positions)

        p.right.upperArm.forearm.length = p.upperArm.forearm.length
        p.upperArm.forearm.length = 1.35
        XCTAssertEqual(p.right.upperArm.forearm.length, 1.35)
        XCTAssertEqual(p.left.upperArm.forearm.length, 1.35)
        var shared = HumanoidProportions()
        shared.upperArm.forearm.length = 1.35
        shared.handSize = 1.08
        XCTAssertEqual(try asset(p).graph, try asset(shared).graph)
    }

    func testRecookPreservesCustomOutputAndUntouchedDrivenSide() throws {
        func translatedRobot(rightHand: Float, driveLeft: Bool = true) throws -> ProcAsset {
            let builder = ProcMeshBuilder()
            let body = try builder.humanoidRobot { $0.right.upperArm.forearm.hand.size = rightHand }
            if driveLeft { try body.expression("left_hand_size", "1.24") }
            let output = try body.then(.transform, named: "positioned", params: ["t": .vec3([3, 0, 0])])
            return try ProcAsset(name: "Positioned Robot", graph: builder.build(output: output))
        }
        let original = try translatedRobot(rightHand: 1)
        let variant = try original.cookHumanoid { $0.right.upperArm.forearm.hand.size = 1.18 }
        let expected = try translatedRobot(rightHand: 1.18).cook([:]).get()
        XCTAssertTrue(variant.rendered.positions == expected.rendered.positions)

        // Explicitly restoring the common value must clear this instance’s driver even
        // though no side literal was authored. The original still evaluates the expression.
        let reset = try original.cookHumanoid { $0.left.upperArm.forearm.hand.size = $0.handSize }
        let inherited = try translatedRobot(rightHand: 1, driveLeft: false).cook([:]).get()
        XCTAssertTrue(reset.rendered.positions == inherited.rendered.positions)
        XCTAssertFalse(try original.cookHumanoid { _ in }.rendered.positions == reset.rendered.positions)
    }

    func testEditingPromotedSideKeepsOtherTargetsOnTheSameControl() throws {
        var sharedDriver = try asset()
        sharedDriver.graph.interface.append(PromotedParam("gloves", value: .float(1.22), targets: [
            .init(node: "robot_body", param: "left_hand_size"),
            .init(node: "robot_body", param: "right_hand_size")
        ]))
        let variation = try sharedDriver.cookHumanoid {
            XCTAssertEqual($0.right.upperArm.forearm.hand.size, 1.22)
            $0.right.upperArm.forearm.hand.size = 1
        }
        var expected = HumanoidProportions()
        expected.left.upperArm.forearm.hand.size = 1.22
        XCTAssertTrue(try asset(expected).cook([:]).get().rendered.positions == variation.rendered.positions)
        XCTAssertEqual(sharedDriver.graph.interface.last?.targets.count, 2)
    }

    func testInvalidSideInputsFailAtAuthoringAndRecook() throws {
        let original = try asset()
        for invalid in [Float.zero, -1, .infinity, .nan] {
            var p = HumanoidProportions()
            p.right.thigh.shin.foot.size = invalid
            XCTAssertThrowsError(try asset(p))
            XCTAssertThrowsError(try original.cookHumanoid { $0.left.upperArm.forearm.length = invalid })
        }
    }
}
