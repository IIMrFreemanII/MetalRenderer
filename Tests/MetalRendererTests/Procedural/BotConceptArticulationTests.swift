import EngineCore
import Foundation
import Procedural
import XCTest
import simd

final class BotConceptArticulationTests: XCTestCase {
    private struct Rig: Decodable {
        struct Pivot: Decodable { let bone, parent: String; let position: SIMD3<Float> }
        let major_pivots, digit_pivots: [Pivot]
    }

    func testShowcaseHandSlidersFollowTheMeasuredJointPaths() throws {
        let folder = Assets.directory
        let asset = try XCTUnwrap(ProcStore.read("botconcept-blockout", in: folder.appendingPathComponent("Procedural")))
        let angles = try JSONDecoder().decode([String: [Float]].self, from: Data(contentsOf: folder
            .appendingPathComponent("Characters/BotConcept/hand-poses.json")))
        // Blueprint control order for each solved pose, including the thumb's two carried axes.
        func finger(_ side: BotConceptControl.Side, _ d: BotConceptControl.Digit) -> [BotConceptControl] {
            BotConceptControl.Segment.allCases.map { .finger(side, d, $0) }
        }
        let pinch = finger(.right, .index) + [.thumbOpposition(.right)] + finger(.right, .thumb)
        let grasp = [BotConceptControl.Digit.index, .middle, .ring, .pinky].flatMap { finger(.left, $0) }
            + [.thumbOpposition(.left)] + finger(.left, .thumb)
        var manual: [BotConceptControl: Float] = [:]
        for (control, angle) in zip(pinch, try XCTUnwrap(angles["pinch"])) { manual[control] = angle }
        for (control, angle) in zip(grasp, try XCTUnwrap(angles["grasp"])) { manual[control] = angle * 0.5 }
        let expected = try asset.botConceptPose(manual)
        let preset = try asset.botConceptPose(hands: [.right: .init(.pinch, progress: 1), .left: .init(.grasp, progress: 0.5)])
        func mesh(_ graph: ProcGraph) throws -> ProcGeo {
            try ProcCooker(environment: .assets).cook(graph, try XCTUnwrap(graph.outputNode)).get()
        }
        let a = try mesh(expected), b = try mesh(preset)
        XCTAssertEqual(a.pointCount, b.pointCount)
        XCTAssertLessThan(zip(a.P, b.P).map { simd_distance($0, $1) }.max() ?? .infinity, 0.000003)
        XCTAssertThrowsError(try asset.botConceptPose(hands: [.left: .init(.grasp, progress: 1.1)]))
    }

    func testCookedRigidOwnersAndPivotsFollowBlueprintHierarchy() throws {
        let folder = Assets.directory
        let rig = try JSONDecoder().decode(Rig.self, from: Data(contentsOf: folder
            .appendingPathComponent("Characters/BotConcept/bot-dimensions.json")))
        let asset = try XCTUnwrap(ProcStore.read("botconcept-blockout", in: folder.appendingPathComponent("Procedural")))
        func cook(_ graph: ProcGraph) throws -> ProcGeo {
            try ProcCooker(environment: .assets).cook(graph, try XCTUnwrap(graph.outputNode)).get()
        }
        let rest = try cook(asset.graph.applying([:]))
        var settings: [BotConceptControl: Float] = [.body(.headTurn): 19]
        var rotations: [String: simd_quatf] = ["Head": simd_quatf(angle: 19 * .pi/180, axis: [0, 1, 0])]
        func rotation(_ degrees: Float, _ axis: SIMD3<Float>) -> simd_quatf {
            simd_quatf(angle: degrees * .pi/180, axis: axis)
        }
        for side in BotConceptControl.Side.allCases {
            let s: Float = side == .left ? 1 : -1, prefix = side.rawValue.capitalized
            let angle: Float = side == .left ? 43 : 21
            settings[.limb(side, .elbow)] = angle
            settings[.limb(side, .shoulderLift)] = angle/2
            settings[.limb(side, .knee)] = angle
            settings[.limb(side, .ankle)] = 9
            settings[.limb(side, .toe)] = 11
            rotations[prefix + "Arm"] = rotation(angle/2, [0,0,s])
            rotations[prefix + "ForeArm"] = rotation(angle, [-1,0,0])
            rotations[prefix + "Leg"] = rotation(angle, [1,0,0])
            rotations[prefix + "Foot"] = rotation(9, [1,0,0])
            rotations[prefix + "ToeBase"] = rotation(11, [-1,0,0])
            for digit in BotConceptControl.Digit.allCases {
                for segment in BotConceptControl.Segment.allCases {
                    let name = prefix + "Hand" + digit.rawValue.capitalized + String(segment.rawValue)
                    let flex = angle / Float(segment.rawValue)
                    settings[.finger(side, digit, segment)] = flex
                    var r = rotation(flex, [-1,0,0])
                    if digit == .thumb && segment == .first {
                        settings[.thumbOpposition(side)] = 25
                        r = rotation(25, [0,0,s]) * r
                    }
                    rotations[name] = r
                }
            }
        }
        // Exercise the height control and unequal bilateral poses together through the serialized graph.
        let scale: Float = 0.75
        let moved = try cook(asset.botConceptPose(settings).applying(["height": .float(1.8 * scale)]))
        guard case let .string(ids, owners) = rest.prims["bone"] else { return XCTFail("Missing owner tags") }
        XCTAssertEqual(rest.prims["bone"], moved.prims["bone"])
        XCTAssertEqual(rest.prims["part"], moved.prims["part"])
        XCTAssertEqual(rest.prims["material"], moved.prims["material"])
        XCTAssertEqual(rest.vertexPoint, moved.vertexPoint)
        var transforms = ["root": matrix_identity_float4x4]
        for joint in rig.major_pivots + rig.digit_pivots {
            for mirrored in joint.bone.hasPrefix("Left") ? [false, true] : [false] {
                func name(_ s: String) -> String { mirrored && s.hasPrefix("Left") ? "Right" + s.dropFirst(4) : s }
                let bone = name(joint.bone), parent = try XCTUnwrap(transforms[name(joint.parent)])
                var j = joint.position / 1000 * scale
                if mirrored { j.x = -j.x }
                let anchor = parent * SIMD4(j, 1)
                let exported = try XCTUnwrap(moved.detail.vectors3("joint_" + bone)?.first)
                XCTAssertLessThan(simd_distance(exported, SIMD3(anchor.x, anchor.y, anchor.z)), 0.000004, bone)
                let r = rotations[bone] ?? simd_quatf(real: 1, imag: .zero)
                var local = simd_float4x4(r)
                local.columns.3 = SIMD4(j - r.act(j), 1)
                transforms[bone] = parent * local
            }
        }
        var worst: Float = 0
        for face in 0..<rest.primCount {
            let transform = try XCTUnwrap(transforms[owners[Int(ids[face])]])
            for vertex in rest.vertexRange(face) {
                let i = Int(rest.vertexPoint[vertex])
                let q = transform * SIMD4(rest.P[i] * scale, 1)
                worst = max(worst, simd_distance(SIMD3(q.x,q.y,q.z), moved.P[i]))
            }
        }
        XCTAssertLessThan(worst, 0.000004, "Every rigid surface must follow its assigned bone exactly once")
        XCTAssertThrowsError(try asset.botConceptPose([.limb(.left,.elbow): 150]))
    }
}
