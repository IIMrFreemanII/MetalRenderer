import Foundation

/// Angles are anatomical degrees in the neutral joint frame. Positive flexion means the same
/// motion on either side. Thumb opposition carries its flexion axis with it.
package enum BotConceptControl: Hashable {
    package enum Side: String, CaseIterable { case left, right }
    package enum Digit: String, CaseIterable { case thumb, index, middle, ring, pinky }
    package enum Segment: Int, CaseIterable { case first = 1, second, third }
    package enum Body: String, CaseIterable {
        case pelvisTurn, waistBend, spineBend, chestTurn, neckTilt, headTurn
    }
    package enum Limb: String, CaseIterable {
        case clavicleLift, shoulderLift, shoulderSwing, elbow, wrist, wristTurn, hip, hipSpread, knee, ankle, toe
    }

    case body(Body)
    case limb(Side, Limb)
    case finger(Side, Digit, Segment)
    case thumbOpposition(Side)

    package var name: String {
        switch self {
        case let .body(body): body.rawValue
        case let .limb(side, limb): side.rawValue + limb.rawValue.prefix(1).uppercased() + limb.rawValue.dropFirst()
        case let .finger(side, digit, segment): side.rawValue + digit.rawValue.capitalized + String(segment.rawValue)
        case let .thumbOpposition(side): side.rawValue + "ThumbOpposition"
        }
    }

    // Axis signs here describe the left joint; rotations (axial vectors) reflect as (+X, -Y, -Z).
    fileprivate var binding: (String, Int, Float, ClosedRange<Float>) {
        typealias Binding = (String, Int, Float, ClosedRange<Float>)
        func paired(_ s: Side, _ b: Binding) -> Binding {
            (s.rawValue.capitalized + b.0, b.1, s == .right && b.1 != 0 ? -b.2 : b.2, b.3)
        }
        switch self {
        case let .body(part):
            switch part {
            case .pelvisTurn: return ("Hips", 1, 1, -25...25)
            case .waistBend: return ("Spine", 0, 1, -15...15)
            case .spineBend: return ("Spine1", 0, 1, -15...15)
            case .chestTurn: return ("Spine2", 1, 1, -25...25)
            case .neckTilt: return ("Neck", 0, 1, -20...20)
            case .headTurn: return ("Head", 1, 1, -50...50)
            }
        case let .limb(s, part):
            let b: Binding
            switch part {
            case .clavicleLift: b = ("Shoulder", 2, 1, 0...15)
            case .shoulderLift: b = ("Arm", 2, 1, 0...90)
            case .shoulderSwing: b = ("Arm", 0, -1, -35...90)
            case .elbow: b = ("ForeArm", 0, -1, 0...90)
            case .wrist: b = ("Hand", 0, -1, -35...35)
            case .wristTurn: b = ("Hand", 1, 1, -45...45)
            case .hip: b = ("UpLeg", 0, -1, -25...65)
            case .hipSpread: b = ("UpLeg", 2, 1, 0...35)
            case .knee: b = ("Leg", 0, 1, 0...90)
            case .ankle: b = ("Foot", 0, 1, -15...25)
            case .toe: b = ("ToeBase", 0, -1, 0...25)
            }
            return paired(s, b)
        case let .finger(s, digit, segment):
            let cap: Float
            switch segment {
            case .first: cap = digit == .thumb ? 65 : 95
            case .second: cap = digit == .thumb ? 75 : 105
            case .third: cap = digit == .thumb ? 75 : 80
            }
            return paired(s, ("Hand" + digit.rawValue.capitalized + String(segment.rawValue), 0, -1, 0...cap))
        case let .thumbOpposition(s): return paired(s, ("HandThumb1", 2, 1, 0...85))
        }
    }

    fileprivate static var controls: [Self] {
        var controls = Body.allCases.map(Self.body)
        for side in Side.allCases {
            controls += Limb.allCases.map { .limb(side, $0) }
            controls.append(.thumbOpposition(side))
            for digit in Digit.allCases {
                controls += Segment.allCases.map { .finger(side, digit, $0) }
            }
        }
        return controls
    }
}

package enum BotConceptGesture: String, CaseIterable { case grasp, pinch }

package struct BotConceptHandPose {
    package let gesture: BotConceptGesture
    package let progress: Float
    package init(_ gesture: BotConceptGesture, progress: Float) {
        self.gesture = gesture
        self.progress = progress
    }
}

extension ProcAsset {
    /// Take an editable graph snapshot at a pose, starting at the asset's authored defaults.
    package func botConceptPose(_ degrees: [BotConceptControl: Float] = [:],
                                hands: [BotConceptControl.Side: BotConceptHandPose] = [:]) throws -> ProcGraph {
        var overrides: [String: ProcParam] = [:]
        for (control, angle) in degrees {
            guard control.binding.3.contains(angle), graph.interface.contains(where: { $0.name == control.name }) else {
                throw ProcGraph.EditError("Invalid angle or unavailable BotConcept control " + control.name)
            }
            overrides[control.name] = .float(angle)
        }
        for (side, pose) in hands {
            let name = side.rawValue + pose.gesture.rawValue.capitalized
            guard (0...1).contains(pose.progress), graph.interface.contains(where: { $0.name == name }) else {
                throw ProcGraph.EditError("Invalid progress or unavailable hand pose " + name)
            }
            overrides[name] = .float(pose.progress)
        }
        return graph.applying(overrides)
    }
}

extension BotConceptDesign {
    func articulate(_ geometry: ProcMeshBuilder.Part, in builder: ProcMeshBuilder,
                    gestures: [String: [Float]]) throws -> ProcMeshBuilder.Part {
        var children: [String: [String]] = [:]
        var joints = Set<String>()
        for pivot in major_pivots + digit_pivots {
            for mirror in pivot.bone.hasPrefix("Left") ? [false, true] : [false] {
                func name(_ s: String) -> String { mirror && s.hasPrefix("Left") ? "Right" + s.dropFirst(4) : s }
                let bone = name(pivot.bone)
                guard bone != "root", joints.insert(bone).inserted else { throw ProcGraph.EditError("Duplicate joint " + bone) }
                children[name(pivot.parent), default: []].append(bone)
            }
        }
        for part in parts where !joints.contains(part.bone) { throw ProcGraph.EditError("Unbound part " + part.id) }
        // Match stored solver results to the blueprint's declared control order and axes.
        // A preset interpolates from the manual angles. A zero weight leaves them untouched.
        var targets: [BotConceptGesture: [String: SIMD3<Float>]] = [:]
        var weights: [BotConceptControl.Side: [BotConceptGesture: ProcMeshBuilder.Scalar]] = [:]
        for gesture in BotConceptGesture.allCases {
            guard let pose = pose_plan.poses.first(where: { $0.id == gesture.rawValue }),
                  let values = gestures[gesture.rawValue], values.count == pose.controls.count else {
                throw ProcGraph.EditError("Missing hand angles for " + gesture.rawValue)
            }
            var joints: [String: SIMD3<Float>] = [:]
            for (control, angle) in zip(pose.controls, values) {
                guard control.angle_deg.count == 2, angle.isFinite,
                      angle >= control.angle_deg[0], angle <= control.angle_deg[1] else {
                    throw ProcGraph.EditError("Hand pose exceeds joint range for " + control.bone)
                }
                joints[control.bone, default: .zero] += control.local_axis * angle
            }
            targets[gesture] = joints
            for side in BotConceptControl.Side.allCases {
                weights[side, default: [:]][gesture] = try builder.scalar(side.rawValue + gesture.rawValue.capitalized,
                                                                          default: 0, span: 0...1)
            }
        }
        var angles: [String: [ProcMeshBuilder.Scalar]] = [:]
        for control in BotConceptControl.controls {
            let (bone, axis, sign, span) = control.binding
            guard joints.contains(bone) else { throw ProcGraph.EditError("Missing control joint " + bone) }
            let slider = try builder.scalar(control.name, default: 0, span: span)
            var rotation = angles[bone] ?? Array(repeating: ProcMeshBuilder.Scalar(0), count: 3)
            var angle = slider * sign
            switch control {
            case let .finger(side, _, _), let .thumbOpposition(side):
                let left = side == .left ? bone : "Left" + bone.dropFirst(5)
                for gesture in BotConceptGesture.allCases {
                    let value = (targets[gesture]?[left] ?? .zero)[axis]
                    let target = side == .right && axis != 0 ? -value : value
                    if let weight = weights[side]?[gesture] { angle = angle + (target - angle) * weight }
                }
            default: break
            }
            rotation[axis] = angle
            angles[bone] = rotation
        }
        var seen = Set<String>(), output = geometry
        func visit(_ bone: String) throws -> [String] {
            guard seen.insert(bone).inserted else { throw ProcGraph.EditError("Joint cycle at " + bone) }
            var subtree = [bone]
            for child in children[bone] ?? [] { subtree += try visit(child) }
            if let r = angles[bone] {
                let turn = try ProcMeshBuilder.Vector3(r[0], r[1], r[2]).bind("rotate", in: builder)
                output = try builder.drivenNode(.rigidjoint, named: "pose_" + bone, inputs: [output],
                    params: ["joint": .string(bone), "owners": .string(subtree.joined(separator: " ")),
                             "rotate": .vec3(turn.value)], channels: turn.channels)
            }
            return subtree
        }
        for root in children["root"] ?? [] { _ = try visit(root) }
        guard seen == joints else { throw ProcGraph.EditError("Disconnected blueprint joint hierarchy") }
        return output
    }
}
