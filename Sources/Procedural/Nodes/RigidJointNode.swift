import simd

/// A rigid turn of an already assembled branch. Descendant joints receive the same transform
/// as their shells, including joints whose own housing has been omitted from the blockout.
enum RigidJointNode {
    static func cook(_ c: ProcCook) throws -> ProcGeo {
        var geo = try c.input()
        let joint = c.string("joint")
        let owners = Set(c.string("owners").split(whereSeparator: \.isWhitespace).map(String.init))
        guard owners.contains(joint) else { throw ProcCookError("Moving bones must include the pivot bone") }
        let angles = c.vec3("rotate")
        guard angles.x.isFinite, angles.y.isFinite, angles.z.isFinite else {
            throw ProcCookError("Joint rotation must be finite")
        }
        func pivot(_ bone: String) throws -> SIMD3<Float> {
            guard let p = geo.detail.vectors3("joint_" + bone)?.first,
                  p.x.isFinite, p.y.isFinite, p.z.isFinite else {
                throw ProcCookError("Missing or invalid pivot for " + bone)
            }
            return p
        }
        let center = try pivot(joint)
        let children = try owners.filter { $0 != joint }.map { ($0, try pivot($0)) }
        guard case let .string(bones, table) = geo.prims["bone"], bones.count == geo.primCount else {
            throw ProcCookError("Rigid Joint needs a primitive string bone attribute")
        }
        // A neutral control forwards the same buffers. Inspect point ownership once a turn
        // actually needs to move them.
        guard angles != .zero else { return geo }
        var ownerAtPoint = [Int32](repeating: -1, count: geo.pointCount)
        for face in 0..<geo.primCount {
            let owner = bones[face]
            guard table.indices.contains(Int(owner)), !table[Int(owner)].isEmpty else {
                throw ProcCookError("Missing bone on primitive \(face)")
            }
            for vertex in geo.vertexRange(face) {
                let i = Int(geo.vertexPoint[vertex])
                guard ownerAtPoint[i] == -1 || ownerAtPoint[i] == owner else {
                    throw ProcCookError("Point \(i) belongs to multiple rigid bones")
                }
                ownerAtPoint[i] = owner
            }
        }
        let moving = table.map { owners.contains($0) }
        let selected = ownerAtPoint.map { $0 >= 0 && moving[Int($0)] }
        let matrix = TransformNodes.matrix(t: .zero, r: angles, s: [1, 1, 1], pivot: center)
        TransformNodes.apply(matrix, to: &geo, points: selected)
        for (bone, p) in children {
            let q = matrix * SIMD4(p, 1)
            geo.detail.set("joint_" + bone, .vector3([SIMD3(q.x, q.y, q.z)]))
        }
        return geo
    }
}
