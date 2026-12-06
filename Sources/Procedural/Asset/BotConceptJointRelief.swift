import simd

/// Cut complementary bevels into facing shell rims, in registered millimetres. The separating
/// plane turns halfway between the fixed and moving owners as the hinge travels. Keeping each
/// rim on its own side leaves room for the bearing in the middle.
struct BotConceptJointRelief {
    let elbow, knee, ankle, toe: SIMD3<Float>

    init(_ pivots: [BotConceptDesign.Pivot]) throws {
        func center(_ name: String) throws -> SIMD3<Float> {
            guard let p = pivots.first(where: { $0.bone == name }) else { throw ProcGraph.EditError("Missing hinge " + name) }
            return p.position
        }
        elbow = try center("LeftForeArm")
        knee = try center("LeftLeg")
        ankle = try center("LeftFoot")
        toe = try center("LeftToeBase")
    }

    private struct Cut {
        let pivot: SIMD3<Float>
        let normals: [SIMD2<Float>]
        let offset, halfGap: Float
        let fixed, alongZ: Bool

        init(_ pivot: SIMD3<Float>, direction: Float, travel: ClosedRange<Float>, gap: Float,
             offset: Float = 0, fixed: Bool, alongZ: Bool = false) {
            self.pivot = pivot
            self.offset = offset
            self.halfGap = gap/2
            self.fixed = fixed
            self.alongZ = alongZ
            normals = [travel.lowerBound, 0, travel.upperBound].map {
                let rad = (direction + (fixed ? 0.5 : -0.5) * $0) * .pi/180
                return [cos(rad), sin(rad)]
            }
        }

        func apply(_ p: SIMD3<Float>) -> SIMD3<Float> {
            var q = p
            for normal in normals {
                let s: Float = fixed ? 1 : -1
                let distance = s * (normal.x * (q.y - pivot.y) + normal.y * (q.z - pivot.z) - offset)
                guard distance < halfGap + 2 else { continue }
                // Smooth the bevel runout into the original surface while retaining the gap.
                let shortfall = halfGap - distance
                let push = shortfall > 2 ? shortfall : (shortfall + 2) * (shortfall + 2) / 8
                if alongZ { q.z += push / (s * normal.y) } else { q.y += push / (s * normal.x) }
            }
            return q
        }
    }

    func apply(_ sections: [[SIMD3<Float>]], part: String) -> [[SIMD3<Float>]] {
        var cuts: [Cut] = []
        switch part {
        case "upper_arm_sleeve", "forearm_sleeve":
            cuts.append(Cut(elbow, direction: 0, travel: -90...0, gap: 2.6, fixed: part == "upper_arm_sleeve"))
        case "thigh_shell", "shin_shell":
            cuts.append(Cut(knee, direction: -8, travel: 0...90, gap: 3.5, fixed: part == "thigh_shell"))
        default: break
        }
        if part == "thigh_shell" || part == "patellar_guard" {
            cuts.append(Cut(knee, direction: -30, travel: 0...90, gap: 3.5, fixed: part == "thigh_shell"))
        }
        if part == "shin_shell" || part == "instep_shell" {
            cuts.append(Cut(ankle, direction: -32, travel: -15...25, gap: 2.5, fixed: part == "shin_shell"))
        }
        if ["instep_shell", "toe_medial_cap", "toe_lateral_cap"].contains(part) {
            // In the orthographic elevations the visible toe seam sits forward of the axle.
            cuts.append(Cut(toe, direction: -90, travel: -25...0, gap: 2, offset: -22,
                            fixed: part == "instep_shell", alongZ: true))
        }
        guard !cuts.isEmpty else { return sections }
        return sections.map { ring in ring.map { p in cuts.reduce(p) { $1.apply($0) } } }
    }
}
