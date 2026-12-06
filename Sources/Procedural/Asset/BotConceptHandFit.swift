import simd

/// Keep the working mechanisms of the palm and digits in their registered frame. The full-body
/// silhouette cannot locate an individual knuckle behind its neighbour in the side projection.
enum BotConceptHandFit {
    typealias Point = SIMD3<Float>

    static func apply(_ rings: [[Point]], part: BotConceptDesign.Part, registered: [[Point]]) -> [[Point]] {
        guard part.group == "Hand", let first = registered.first, !first.isEmpty else { return rings }
        let construction = part.construction
        if ["palm_carrier", "palm_dorsal_shell", "palm_liner"].contains(part.id),
           let pivot = construction.pivot, let station = construction.stations?.first, station.count == 5 {
            let x = first.map(\.x)
            let wristX = pivot.x + (x.min()! + x.max()!) / 2 - construction.center.x - station[1]
            let wristY = pivot.y + first[0].y - construction.center.y + construction.size.y / 2
            return palm(registered, wrist: SIMD2(wristX, wristY), part: part.id)
        }
        if part.shape == "pad" {
            // The unspecialised primitive has a symmetric envelope. Recover the registered centre
            // so the contact patch is constructed in the same local frame as its rigid owner.
            let points = registered.flatMap { $0 }
            let center = (points.reduce(points[0], simd_min) + points.reduce(points[0], simd_max)) * 0.5
            return crownedPad(center: center, size: construction.size)
        }
        guard part.id.hasSuffix("_link"), let pivot = construction.pivot, let end = construction.endpoint,
              let station = construction.stations?.first, station.count == 5 else { return registered }
        // The lower ring is uniform in azimuth. Its centroid gives the displacement from the
        // construction frame to the registered hand, including wrist and palm offsets.
        let rest = Point(construction.center.x + station[1], construction.center.y - construction.size.y / 2,
                         construction.center.z + station[2])
        let offset = first.reduce(.zero, +) / Float(first.count) - rest
        let proximal = pivot + offset, distal = end + offset
        let terminal = part.id.contains("_distal_")

        // On the closing (+Z) side of a hinge, cut back both facing edges to complementary
        // bevels. The recess follows the pin axis (X), leaving the race exposed at the joint.
        let tangent = tan(Float(105) * .pi / 360)
        func relieved(_ z: Float, joint: Point, distance: Float) -> Float {
            let clearance: Float = 0.6
            return min(z, joint.z + max(0, distance - clearance) / tangent)
        }
        return registered.map { ring in
            ring.map { p in
                var z = relieved(p.z, joint: proximal, distance: proximal.y - p.y)
                if !terminal { z = relieved(z, joint: distal, distance: p.y - distal.y) }
                return Point(p.x, p.y, z)
            }
        }
    }

    private static func palm(_ rings: [[Point]], wrist: SIMD2<Float>, part: String) -> [[Point]] {
        let low = rings[0][0].y
        func smooth(_ f: Float) -> Float {
            let t = min(1, max(0, f))
            return t*t*(3 - 2*t)
        }
        return rings.map { ring in
            var y = ring[0].y
            if part != "palm_dorsal_shell" {
                // The barrels bridge the reveal; set back the distal palm lip as fingers rise on flexion.
                let blendEnd = wrist.y - 74
                y += max(0, wrist.y - 89 - low) * min(1, max(0, (blendEnd-y) / (blendEnd-low)))
            }
            // Scallop the medial palm around the two-axis saddle, fading the cut into the wrist.
            let blend = smooth((y - wrist.y + 100)/20) * smooth((wrist.y - 29 - y)/14)
            let xs = ring.map(\.x)
            let lo = xs.min()!, hi = xs.max()!
            let trimmed = lo + max(0, wrist.x - 18 - lo)*blend
            return ring.map { p in
                var q = Point(trimmed + (p.x-lo)*(hi-trimmed)/(hi-lo), y, p.z)
                if part == "palm_carrier" {
                    // The ring and little knuckles sit successively lower. Bring the stationary
                    // carrier down to their bearings and retain the web around the thumb race.
                    let reach = 2*smooth((q.x-wrist.x+4)/12) + 5*smooth((q.x-wrist.x-15)/10)
                    q.y -= reach * min(1, max(0, (wrist.y-74-q.y)/15))
                    let seat = min(1, max(0, (wrist.x-1-q.x)/16))
                    q.x -= 1.2 * seat * max(0, 1-abs(q.y-wrist.y+45)/20)
                }
                return q
            }
        }
    }

    private static func crownedPad(center: Point, size: Point) -> [[Point]] {
        // A rounded lozenge with a broad front face nests in the shell and grows narrower
        // toward either end. Keep finite top and bottom rings for the closed loft caps.
        let sections: [(height: Float, width: Float)] = [(-1, 0.30), (-0.86, 0.75), (-0.54, 0.95),
                                                         (0, 1), (0.54, 0.95), (0.86, 0.75), (1, 0.30)]
        return sections.map { t, w in
            (0..<20).map { i in
                let a = Float(i) * 2 * .pi / 20
                let x = cos(a), z = -sin(a)
                let section = Point(copysign(pow(abs(x), 0.72), x) * w, t,
                                    copysign(pow(abs(z), 0.62), z) * (0.5 + 0.5*w))
                return center + size * section * 0.5
            }
        }
    }
}
