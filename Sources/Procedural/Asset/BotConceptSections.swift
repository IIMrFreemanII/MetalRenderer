import simd

extension BotConceptDesign.Part {
    typealias Point = SIMD3<Float>

    func rings(guides: [BotConceptContour]) throws -> [[Point]] {
        if let rows = construction.z_sections_world_mm {
            return try ringSeries(rows, guides: guides, directionZ: true)
        }
        if let stations = construction.stations {
            let c = construction.center, s = construction.size
            let rows = try stations.map { station -> [Float] in
                guard station.count == 5 else { throw ProcGraph.EditError("Invalid station for " + id) }
                let x = c.x + station[1], z = c.z + station[2]
                return [c.y + s.y * (station[0] - 0.5), x, station[3], z - station[4]/2, z + station[4]/2]
            }
            return try ringSeries(rows, guides: guides, directionZ: false)
        }
        if id == "sternum_lamp" {
            let c = construction.center, s = construction.size
            return [Float(-0.5), -0.47, -0.4, 0.4, 0.47, 0.5].map { t in
                let xRadius: Float = abs(t) > 0.49 ? 0.15 : abs(t) > 0.45 ? s.x*0.36 : s.x/2
                return (0..<12).map { j in
                    let a = Float(j)*2 * .pi/12
                    return c + Point(xRadius*cos(a), t*s.y, -sin(a))
                }
            }
        }
        // Hinge cylinders span X; the wrist and waist turn about Y. Round each end of the
        // cylinder within the blueprint envelope. The same blockout also stands in for the wrist cross.
        let vertical = ["wrist_collar", "waist_bearing"].contains(id)
        let c = construction.center, s = construction.size
        return [Float(-0.5), -0.43, 0.43, 0.5].map { t in
            let radius: Float = abs(t) > 0.45 ? 0.46 : 0.5
            return (0..<24).map { j in
                let a = 2 * Float.pi * Float(j) / 24
                return c + s * (vertical ? Point(radius*cos(a), t, -radius*sin(a)) : Point(t, radius*cos(a), radius*sin(a)))
            }
        }
    }

    // Rows in either sweep frame: axial station, transverse center and width, low and high
    // extent on the other transverse axis. This also handles foot profiles advancing along Z.
    private func ringSeries(_ rows: [[Float]], guides: [BotConceptContour], directionZ: Bool) throws -> [[Point]] {
        guard rows.count >= 2, rows.allSatisfy({ $0.count == 5 && $0[2] > 0 && $0[4] > $0[3] }),
              zip(rows, rows.dropFirst()).allSatisfy({ $0[0] < $1[0] }) else {
            throw ProcGraph.EditError("Invalid ordered section table for " + id)
        }
        var rings: [[Point]] = []
        for i in 0..<rows.count-1 {
            let a = rows[i], b = rows[i+1]
            let steps = max(1, Int(ceil((b[0]-a[0]) / (guides.isEmpty ? 32 : 8))))
            for j in 0..<steps {
                let t = Float(j)/Float(steps)
                let row = zip(a, b).map { $0 + ($1-$0)*t }
                rings.append(ring(row, guides: guides, directionZ: directionZ))
            }
        }
        rings.append(ring(rows[rows.count-1], guides: guides, directionZ: directionZ))
        return rings
    }

    private func ring(_ row: [Float], guides: [BotConceptContour], directionZ: Bool) -> [Point] {
        let station = row[0]
        var left = row[1] - row[2]/2, right = row[1] + row[2]/2
        var lower = row[3], upper = row[4]
        for guide in guides {
            let axis = guide.id == "instep_shell_instep_roof" ? 0 : 1
            let hits = guide.crossings(at: station, along: axis)
            guard let lo = hits.min(), let hi = hits.max() else { continue }
            switch guide.id {
            case "thigh_shell_outer_lateral", "shin_shell_lateral": right = hi
            case "thigh_shell_outer_medial", "shin_shell_medial": left = lo
            case "thigh_shell_anterior", "shin_shell_anterior", "breastplate_chest_profile",
                 "pelvis_shield_pelvis_front_profile", "instep_shell_instep_roof": upper = hi
            case "thigh_shell_posterior", "shin_shell_posterior": lower = lo
            case "breastplate_front_right_outline": right = hi; left = -hi
            case "instep_shell_instep_top_lateral": right = hi; left = 2*row[1] - hi
            default: break
            }
        }
        if id == "breastplate" {
            // At the neckline the shared interface takes precedence over the silhouette of
            // the whole shoulder behind it. Land exactly on the documented upper arc.
            let top = construction.center.y + construction.size.y/2
            let k = min(max((station-top+22)/22, 0), 1)
            left += k*(row[1]-row[2]/2-left)
            right += k*(row[1]+row[2]/2-right)
            lower += k*(row[3]-lower)
            upper += k*(row[4]-upper)
        }
        // An observed silhouette can converge to a single tip. Keep the end cap
        // finite and smaller than a millimetre, preserving the axial height exactly.
        let center = SIMD2((left + right)/2, (lower + upper)/2)
        let radius = SIMD2(max(0.35, (right-left)/2), max(0.35, (upper-lower)/2))
        let count = group == "Hand" ? 16 : 32
        let front = ["breastplate", "pelvis_shield"].contains(id)
        let back = ["scapula_shell", "spine_cover", "sacral_shell", "palm_dorsal_shell"].contains(id)
        if front || back {
            // A returned outer panel: both tangents remain on the station's back plane. Its
            // return follows the outer arc and meets it around the two narrow side walls.
            let direction: Float = front ? 1 : -1
            let outer = (0...count/2).map { j -> Point in
                let a = Float.pi * (Float(j)/Float(count/2) - 0.5)
                return [center.x + radius.x*sin(a), station,
                        center.y + direction * radius.y * (2*cos(a)-1)]
            }
            let wall = min(3, radius.y*0.5)
            let inner = outer.reversed().map { Point($0.x, $0.y, $0.z-direction*wall) }
            let perimeter = outer + inner
            return front ? perimeter : Array(perimeter.reversed())
        }

        // Rounded rectangles carry the sole; the instep roof and limb shells follow oval arcs.
        let boxy = directionZ && id != "instep_shell"
        return (0..<count).map { j in
            let a = Float(j) * 2 * .pi / Float(count)
            func ordinate(_ v: Float) -> Float {
                boxy ? copysign(pow(abs(v), 0.45), v) : v
            }
            let x = center.x + radius.x * ordinate(cos(a))
            let cross = radius.y * ordinate(sin(a))
            return directionZ ? [x, center.y + cross, station] : [x, station, center.y - cross]
        }
    }
}
