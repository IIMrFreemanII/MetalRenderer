import simd

/// Visible profile refinements in registered millimetres from the side elevation in BlueprintArt/body.png.
/// Z = (793 − u) × 1.525, Y = (946 − v) × 1800 / 927. The contact surfaces stay at
/// their design elevations. The ankle bearings stay on their registered axis.
enum BotConceptSagittalFit {
    private typealias Point = SIMD3<Float>

    /// Ordinates at a visible edge, in order along the abscissa. Hold an endpoint outside its measured span.
    private struct Rail {
        let samples: [SIMD2<Float>]
        init(_ samples: [SIMD2<Float>]) { self.samples = samples }
        func at(_ x: Float) -> Float {
            for (a, b) in zip(samples, samples.dropFirst()) where x <= b.x {
                return a.y + (b.y-a.y)*max(0, (x-a.x)/(b.x-a.x))
            }
            return samples[samples.count-1].y
        }
    }

    // Coordinates run heel → toes. The opening at midsole is bracketed by two flat contact patches.
    private static let sole = Rail([[-54, 2], [-47, 0], [14, 0], [20, 9], [25, 21], [37, 20], [50, 17],
                                    [60, 14], [70, 7], [78, 0], [175, 0], [185, 3], [194, 10], [198, 12]])
    private static let heel = Rail([[-53, 48], [-50, 73], [-46, 95], [-42, 105], [-36, 116], [-29, 123]])
    private static let roof = Rail([[35, 162], [45, 161], [50, 158], [60, 146], [70, 127], [85, 105],
                                    [100, 86], [115, 72], [130, 60], [140, 52], [150, 48], [160, 43],
                                    [175, 37], [185, 33], [191, 29], [198, 16]])

    /// Receives the blueprint and orthographic registration already applied, before conversion to metres.
    static func apply(_ sections: [[SIMD3<Float>]], part: String) -> [[SIMD3<Float>]] {
        switch part {
        case "heel_cup", "heel_pad", "foot_carrier", "instep_shell", "toe_bridge",
             "toe_medial_cap", "toe_lateral_cap", "toe_medial_pad", "toe_lateral_pad":
            return sections.map { footRing($0, part: part) }
        default: return sections
        }
    }

    private static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b-a)*min(1, max(0, t)) }

    private static func footRing(_ ring: [Point], part: String) -> [Point] {
        let ymin = ring.map(\.y).min()!, ymax = ring.map(\.y).max()!
        guard ymax > ymin else { return ring }
        return ring.map { p in
            var q = p
            let z = q.z
            var low = ymin, high = ymax
            switch part {
            case "heel_cup":
                high = mix(heel.at(z), ymax, (z+29)/26)
                low = min(low, 7)
            case "heel_pad":
                // Extend the toe-facing end of the heel pad to the first rise of the arch.
                if z > -10 { q.z += 9*min(1, (z+10)/16) }
                low = sole.at(q.z)
                high = low + (ymax-ymin)
            case "foot_carrier":
                low = sole.at(z) + 2
                high = max(low + 15, ymax)
            case "instep_shell":
                high = mix(ymax, roof.at(z), (z-15)/30)
                low = min(ymin, max(6, sole.at(z) + 3))
            case "toe_bridge":
                low = min(ymin, 5)
                // This backing is visible through the gap between the instep and toe caps.
                // Follow their roof with a recessed seam down to the tip.
                high = max(ymax, roof.at(z) - 4)
            case "toe_medial_cap", "toe_lateral_cap":
                low = min(ymin, max(5, sole.at(z) + 3))
                high = roof.at(z)
            default:  // paired rubber forefoot pads
                // Their posterior edges start beneath the metatarsals; retain the toe endpoints.
                q.z -= 36*min(1, max(0, (143-z)/31))
                low = sole.at(q.z)
                high = low + ymax-ymin
            }
            q.y = mix(low, max(high, low+1), (p.y-ymin)/(ymax-ymin))
            return q
        }
    }
}
