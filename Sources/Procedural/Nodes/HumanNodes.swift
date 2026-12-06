import Characters
import Foundation
import simd

/// The rest points carry the editable proportions. Joint names link them to the character kit's
/// skeleton even when an upstream operation changes their point order.
enum HumanNodes {
    private static func kit() throws -> CharacterKit {
        guard let kit = CharacterKit.shared() else {
            throw ProcCookError("Could not load the human character kit from \(CharacterLibrary.directory.path)")
        }
        return kit
    }

    private static func jointNames(_ body: SkinnedCharacter) -> [String] {
        body.jointNames.map { $0.replacingOccurrences(of: "mixamorig:", with: "") }
    }

    private struct LimbJoint: Hashable {
        let side: RobotLimbSide
        let part: RobotLimbPart
    }

    private static let limbRoots: [String: LimbJoint] = {
        var roots: [String: LimbJoint] = [:]
        for side in RobotLimbSide.allCases {
            for part in RobotLimbPart.allCases {
                roots[side.jointPrefix + part.joint] = LimbJoint(side: side, part: part)
            }
        }
        return roots
    }()

    /// Finger and toe descendants inherit their hand or foot even when their own name has no side prefix.
    private static func limbJoints(_ body: SkinnedCharacter, _ names: [String]) -> [LimbJoint?] {
        var limbs = [LimbJoint?](repeating: nil, count: names.count)
        for (i, name) in names.enumerated() {
            if let root = limbRoots[name] {
                limbs[i] = root
            } else {
                let parent = body.joints[i].parent
                if parent >= 0, let limb = limbs[parent], limb.part == .handSize || limb.part == .footSize {
                    limbs[i] = limb
                }
            }
        }
        return limbs
    }

    static func rest() throws -> ProcGeo {
        let body = try kit().base.character
        let names = jointNames(body)
        var g = ProcGeo()
        g.P = CharacterBase.bindPositions(body)
        let limbs = limbJoints(body, names)
        var groups = [String?](repeating: nil, count: names.count)
        for (i, joint) in body.joints.enumerated() {
            let parent = joint.parent
            if parent >= 0 {
                g.vertexPoint.append(Int32(parent))
                g.vertexPoint.append(Int32(i))
                g.primStart.append(Int32(g.vertexPoint.count))
                g.primClosed.append(false)
            }

            switch names[i] {
            case "Hips": groups[i] = "pelvis"
            case "Spine", "Spine1", "Spine2": groups[i] = "torso"
            case "Neck": groups[i] = "neck"
            case "Head": groups[i] = "head"
            default:
                if let limb = limbs[i] {
                    groups[i] = limb.part.group
                } else if parent >= 0, groups[parent] == "head" {
                    groups[i] = "head"
                }
            }
        }
        g.syncCounts()
        g.points.set("joint", .string(names.indices.map { Int32($0 + 1) }, table: [""] + names))
        g.points.set("scale", .vector3(Array(repeating: SIMD3(repeating: 1), count: names.count)))
        for group in Set(groups.compactMap { $0 }).sorted() {
            g.points.setGroup(group, groups.map { $0 == group })
        }
        return g
    }

    private static func applyLimbScales(_ cook: ProcCook, _ body: SkinnedCharacter, _ names: [String],
                                        to scales: inout [SIMD3<Float>]) throws {
        var overrides: [LimbJoint: Float] = [:]
        for side in RobotLimbSide.allCases {
            for part in RobotLimbPart.allCases {
                let key = part.parameter(on: side)
                guard case .float(let value) = cook.param(key), value.isFinite, value >= 0 else {
                    throw ProcCookError("\(key) needs a finite nonnegative float scale")
                }
                if value > 0 { overrides[LimbJoint(side: side, part: part)] = value }
            }
        }
        guard !overrides.isEmpty else { return }
        for (i, limb) in limbJoints(body, names).enumerated() {
            if let limb, let value = overrides[limb] { limb.part.apply(value, to: &scales[i]) }
        }
    }

    static func body(_ c: ProcCook) throws -> ProcGeo {
        let rig = try c.input()
        let kit = try kit()
        let body = kit.base.character
        let names = jointNames(body)
        guard rig.pointCount == names.count else {
            throw ProcCookError("\(c.node.spec.title) needs all \(names.count) joint points, received \(rig.pointCount)")
        }
        guard case .string(let rows, let table)? = rig.points["joint"], rows.count == names.count,
              let scales = rig.points.vectors3("scale"), scales.count == names.count else {
            throw ProcCookError("\(c.node.spec.title) needs a string joint and a vector3 scale on each joint point")
        }

        var rowByJoint: [String: Int] = [:]
        for (i, row) in rows.enumerated() {
            guard table.indices.contains(Int(row)) else { throw ProcCookError("Invalid joint name at point \(i)") }
            let name = table[Int(row)]
            guard rowByJoint.updateValue(i, forKey: name) == nil else { throw ProcCookError("Duplicate joint \(name)") }
            let p = rig.P[i], s = scales[i]
            guard finite(p), finite(s), all(s .> .zero) else {
                throw ProcCookError("Joint \(name) needs a finite position and positive finite scale components")
            }
        }
        let order = try names.map { name in
            guard let i = rowByJoint[name] else { throw ProcCookError("Missing joint \(name)") }
            return i
        }
        var orderedScales = order.map { scales[$0] }
        if c.node.kind == .robotbody { try applyLimbScales(c, body, names, to: &orderedScales) }
        let (shape, joints) = CharacterBuilder.reshapeRig(kit, jointPositions: order.map { rig.P[$0] }, scales: orderedScales)
        var g: ProcGeo
        if c.node.kind == .robotbody {
            g = try RobotBody.geometry(joints: Dictionary(uniqueKeysWithValues: zip(names, joints)),
                                       scales: Dictionary(uniqueKeysWithValues: zip(names, orderedScales)))
        } else {
            let surface = CharacterBuilder.mesh(shape, base: body, morphs: kit.morphs, bind: joints)
            g = skin(body, positions: surface.positions, normals: surface.normals)
        }
        let floor: Float = c.bool("ground") ? g.bounds.lo.y : 0
        if floor != 0 {
            for i in g.P.indices { g.P[i].y -= floor }
        }
        for (name, p) in zip(names, joints) {
            g.detail.set("joint_" + name, .vector3([p - SIMD3(0, floor, 0)]))
        }
        return g
    }

    private static func skin(_ body: SkinnedCharacter, positions: [SIMD3<Float>], normals: [SIMD3<Float>]) -> ProcGeo {
        var g = ProcGeo()
        g.P = positions
        g.vertexPoint = body.indices.map { Int32($0) }
        g.primStart = (0...body.triangleCount).map { Int32($0 * 3) }
        g.primClosed = Array(repeating: true, count: body.triangleCount)
        g.syncCounts()
        g.points.set("N", .vector3(normals))
        g.vertices.set("uv", .vector2(body.indices.map { body.uvs[Int($0)] }))
        let materials = body.materials.map { Int32($0) + 1 }
        g.prims.set("material", .string(materials, table: [""] + CharacterBuilder.surfaceNames))
        return g
    }

    private static func finite(_ p: SIMD3<Float>) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite
    }
}
