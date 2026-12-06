import Characters
import EngineCore
import simd

/// Each mechanical piece moves rigidly with one bone. The transform takes its authored geometry
/// into the clip skeleton's bind pose; most pieces were already built in that pose.
struct RobotCrowdAttachment {
    let joint: Int
    var rotation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var translation = SIMD3<Float>.zero
}

struct RobotCrowdRig {
    let bind: [SIMD3<Float>]
    let attachments: [RobotCrowdAttachment]

    init(geo: ProcGeo, reference: SkinnedCharacter, compact: Bool) throws {
        let names = reference.jointNames.map { $0.replacingOccurrences(of: "mixamorig:", with: "") }
        let indices = Dictionary(uniqueKeysWithValues: zip(names, names.indices))
        func joint(_ name: String) throws -> Int {
            guard let i = indices[name] else { throw ProcCookError("Robot animation skeleton is missing " + name) }
            return i
        }

        if compact {
            (bind, attachments) = try Self.service(geo, reference, joint: joint)
        } else {
            bind = try names.map { name in
                guard let p = geo.detail.vectors3("joint_" + name)?.first else {
                    throw ProcCookError("Robot Body is missing its solved joint " + name)
                }
                return p
            }
            guard case .string(let rows, let table)? = geo.prims["bone"] else {
                throw ProcCookError("Robot Body needs a bone on every housing")
            }
            let joints = try table.map { $0.isEmpty ? -1 : try joint($0) }
            attachments = try rows.map {
                let i = Int($0)
                guard joints.indices.contains(i), joints[i] >= 0 else { throw ProcCookError("Unbound robot housing") }
                return RobotCrowdAttachment(joint: joints[i])
            }
        }
    }

    private static func service(_ geo: ProcGeo, _ reference: SkinnedCharacter, joint: (String) throws -> Int)
        throws -> ([SIMD3<Float>], [RobotCrowdAttachment]) {
        typealias Point = SIMD3<Float>
        // Measure the cooked groups so edits to shoulder width and leg length also move the pivots.
        var boxes: [String: AABB] = [:]
        for group in geo.prims.groups {
            var bounds = AABB()
            for p in group.members.indices where group.members[p] {
                for point in geo.primPoints(p) { bounds.grow(geo.P[Int(point)]) }
            }
            if !bounds.isEmpty { boxes[group.name] = bounds }
        }
        func box(_ name: String) throws -> AABB {
            guard let b = boxes[name] else { throw ProcCookError("Service robot is missing part " + name) }
            return b
        }
        let rest = CharacterBase.bindPositions(reference)
        var pivots = [Point?](repeating: nil, count: rest.count)
        var parts: [String: RobotCrowdAttachment] = [:]
        func attach(_ names: [String], to bone: String) throws {
            let attachment = RobotCrowdAttachment(joint: try joint(bone))
            for name in names { parts[name] = attachment }
        }
        let hips = try box("pelvis").centroid, waist = try box("waist_bearing").centroid
        let chest = try box("torso").centroid, neck = try box("neck"), head = try box("head")
        pivots[try joint("Hips")] = hips
        pivots[try joint("Spine")] = waist
        pivots[try joint("Spine1")] = (waist + chest) * 0.5
        pivots[try joint("Spine2")] = chest
        pivots[try joint("Neck")] = Point(neck.centroid.x, neck.lo.y, neck.centroid.z)
        pivots[try joint("Head")] = Point(head.centroid.x, head.lo.y, head.centroid.z)
        pivots[try joint("HeadTop_End")] = Point(head.centroid.x, head.hi.y, head.centroid.z)

        try attach(["pelvis"], to: "Hips")
        try attach(["waist_bearing"], to: "Spine")
        try attach(["torso", "chest_panel", "status_lamp"] + boxes.keys.filter { $0.hasPrefix("grille_") }, to: "Spine2")
        try attach(["neck"], to: "Neck")
        try attach(["head", "chin_guard", "visor", "left_optic", "right_optic"], to: "Head")

        let leftArm = rest[try joint("LeftArm")], rightArm = rest[try joint("RightArm")]
        for prefix in ["left_", "right_"] {
            let shoulder = try box(prefix + "shoulder").centroid
            // The service recipe labels the sides as seen from the front.
            let side = (shoulder.x > chest.x) == (leftArm.x > rightArm.x) ? "Left" : "Right"
            let arm = try joint(side + "Arm"), forearm = try joint(side + "ForeArm"), hand = try joint(side + "Hand")
            let clavicle = try joint(side + "Shoulder"), spine = try joint("Spine2")
            let fraction = (rest[clavicle].x - rest[spine].x) / (rest[arm].x - rest[spine].x)
            pivots[clavicle] = chest + (shoulder - chest) * fraction
            pivots[arm] = shoulder
            let elbow = try box(prefix + "elbow").centroid, clamp = try box(prefix + "hand")
            let wrist = Point(clamp.centroid.x, clamp.hi.y, clamp.centroid.z)
            func reorient(_ start: Point, _ end: Point, target: Point, from a: Int, to b: Int) -> RobotCrowdAttachment {
                let rotation = simd_quatf(from: simd_normalize(end - start), to: simd_normalize(rest[b] - rest[a]))
                return RobotCrowdAttachment(joint: a, rotation: rotation, translation: target - rotation.act(start))
            }
            let upper = reorient(shoulder, elbow, target: shoulder, from: arm, to: forearm)
            let tElbow = upper.rotation.act(elbow) + upper.translation
            let lower = reorient(elbow, wrist, target: tElbow, from: forearm, to: hand)
            pivots[forearm] = tElbow
            pivots[hand] = lower.rotation.act(wrist) + lower.translation
            parts[prefix + "shoulder"] = upper
            parts[prefix + "arm"] = upper
            parts[prefix + "elbow"] = lower
            parts[prefix + "forearm"] = lower
            let gripper = RobotCrowdAttachment(joint: hand, rotation: lower.rotation, translation: lower.translation)
            for name in ["hand", "front_jaw", "rear_jaw"] { parts[prefix + name] = gripper }

            let knee = try box(prefix + "knee").centroid, ankle = try box(prefix + "ankle").centroid
            pivots[try joint(side + "UpLeg")] = Point(knee.x, hips.y, knee.z)
            pivots[try joint(side + "Leg")] = knee
            pivots[try joint(side + "Foot")] = ankle
            try attach([prefix + "thigh"], to: side + "UpLeg")
            try attach(["knee", "leg", "shin_cover"].map { prefix + $0 }, to: side + "Leg")
            try attach(["ankle", "boot", "toe_cap"].map { prefix + $0 }, to: side + "Foot")
        }
        // The original local spacing suffices for joints without geometry (e.g. the gripper's finger bones).
        var bind = rest
        for (i, bone) in reference.joints.enumerated() {
            if let pivot = pivots[i] { bind[i] = pivot }
            else if bone.parent >= 0 { bind[i] += bind[bone.parent] - rest[bone.parent] }
        }
        var attachments = Array(repeating: RobotCrowdAttachment(joint: -1), count: geo.primCount)
        for group in geo.prims.groups {
            guard let binding = parts[group.name] else { continue }
            for p in group.members.indices where group.members[p] { attachments[p] = binding }
        }
        guard attachments.allSatisfy({ $0.joint >= 0 }) else { throw ProcCookError("Unbound service robot part") }
        return (bind, attachments)
    }
}
