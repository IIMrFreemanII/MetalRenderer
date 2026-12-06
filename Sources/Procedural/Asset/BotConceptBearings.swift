import simd

extension BotConceptDesign.Part {
    /// Build the working X-axis bearings in registered space. A displacement field applied
    /// across a bore would shear its axis. The axle and both bore rims share the blueprint pivot.
    func articulatedBearing(in builder: ProcMeshBuilder, pivots: [BotConceptDesign.Pivot],
                            parts: [String: BotConceptDesign.Part]) throws -> ProcMeshBuilder.Part? {
        let joint: String
        switch id {
        case "elbow_yoke", "elbow_rotor", "elbow_axle": joint = "LeftForeArm"
        case "knee_journal", "knee_spindle", "knee_medial_cheek", "knee_lateral_cheek": joint = "LeftLeg"
        case "ankle_journal", "ankle_spindle", "ankle_medial_yoke", "ankle_lateral_yoke": joint = "LeftFoot"
        case "forefoot_pin", "forefoot_barrel": joint = "LeftToeBase"
        default:
            guard group == "Hand", id.hasSuffix("_race") || id.hasSuffix("_pin") else { return nil }
            joint = bone
        }
        guard let pivot = pivots.first(where: { $0.bone == joint })?.position else {
            throw ProcGraph.EditError("Missing bearing pivot for " + id)
        }
        let width = construction.size.x, radius = construction.size.y / 2
        func turned(_ name: String, from lo: Float, to hi: Float, bore: Float, outside: Float) throws -> ProcMeshBuilder.Part {
            // Outer edge advances along X so the revolved quads face radially outward.
            let path: [SIMD2<Float>] = [[lo, outside], [hi, outside], [hi, bore], [lo, bore]]
            let profile = try builder.node(.add, named: name + "_profile", params: [
                "points": .points(path.map { (pivot + SIMD3($0.x, $0.y, 0)) / 1000 }),
                "connect": .string("closed")])
            return try profile.then(.revolve, named: name, params: [
                "origin": .vec3(pivot / 1000), "dir": .vec3([1, 0, 0]), "divs": .int(64)])
        }
        switch id {
        case "elbow_yoke":
            let inner = try turned(id + "_inner", from: -width/2, to: -16, bore: 8, outside: radius)
            let outer = try turned(id + "_outer", from: 16, to: width/2, bore: 8, outside: radius)
            let bridge = try builder.box(id + "_bridge", width: width / 1000, height: 0.003, depth: 0.012,
                center: .init(pivot.x/1000, (pivot.y + 24.5)/1000, pivot.z/1000))
            return try builder.merge([inner, outer, bridge], named: id)
        case "elbow_rotor": return try turned(id, from: -width/2, to: width/2, bore: 8.2, outside: radius)
        case "knee_journal", "knee_medial_cheek", "knee_lateral_cheek":
            let dx = center.x - pivot.x
            return try turned(id, from: dx-width/2, to: dx+width/2, bore: 11, outside: radius)
        case "forefoot_barrel": return try turned(id, from: -width/2, to: width/2, bore: 4.6, outside: radius)
        case "ankle_journal": return try turned(id, from: -width/2, to: width/2, bore: 8, outside: radius)
        case "ankle_medial_yoke", "ankle_lateral_yoke":
            // One closed radial cross section around the bore, with an elongated lower cheek
            // reaching into the heel carrier. The end section is welded to the start section.
            let offset = center.x - pivot.x
            let bottom = max(26, pivot.y - (center.y - size.y/2))
            let sections: [[SIMD3<Float>]] = (0...64).map { i in
                let theta = Float(i % 64) * .pi / 32
                let y = cos(theta), z = sin(theta)
                let radiusY: Float = y < 0 ? bottom : 25
                func p(_ dx: Float, _ ry: Float, _ rz: Float) -> SIMD3<Float> {
                    (pivot + SIMD3(offset + dx, y*ry, z*rz)) / 1000
                }
                return [p(-width/2, 8, 8), p(width/2, 8, 8), p(width/2, radiusY, 26), p(-width/2, radiusY, 26)]
            }
            return try builder.loft(id + "_rim", sections: sections, capped: false)
                .then(.fuse, named: id, params: ["dist": .float(0.000001)])
        default:
            var bore: Float = 0
            if id.hasSuffix("_race") {
                guard let pin = parts[String(id.dropLast(5)) + "_pin"] else { throw ProcGraph.EditError("Missing pin for " + id) }
                bore = pin.construction.size.y / 2 + 0.15
            }
            return try turned(id, from: -width/2, to: width/2, bore: bore, outside: radius)
        }
    }
}
