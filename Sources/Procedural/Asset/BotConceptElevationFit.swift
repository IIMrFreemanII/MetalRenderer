import Modeling
import simd

/// Fits the registered neutral exterior in millimetres. Every housing in a family receives the
/// same horizontal map at each elevation, so overlapping parts retain their relative placement.
struct BotConceptElevationFit {
    private struct Station {
        var y: Float
        /// xmin, xmax, zmin, zmax of the unfitted family at this elevation.
        var bounds: SIMD4<Float>
        var offsets: SIMD4<Float>
    }

    private let stations: [String: [Station]]

    init(profiles: [String: [[Float?]]], families: [String: [[[SIMD3<Float>]]]]) throws {
        var result: [String: [Station]] = [:]
        for (name, guideRows) in profiles {
            var rows = guideRows
            guard let parts = families[name], !parts.isEmpty, !rows.isEmpty else {
                throw ProcGraph.EditError("Missing geometry or calibration rows for " + name)
            }
            var heights: [Float] = []
            for row in rows {
                guard row.count == 5, let y = row[0], y.isFinite,
                      row.compactMap({ $0 }).allSatisfy(\.isFinite),
                      heights.last.map({ y > $0 }) ?? true else {
                    throw ProcGraph.EditError("Invalid calibration row or elevation order for " + name)
                }
                for i in [1, 3] {
                    if let lo = row[i], let hi = row[i + 1], lo > hi {
                        throw ProcGraph.EditError("Inverted calibration bounds for " + name)
                    }
                }
                heights.append(y)
            }
            // The active surface can change within a few millimetres at the waist where the
            // breastplate ends and the pelvis begins. Measure those intermediate sections too.
            if name == "trunk" {
                var dense: [[Float?]] = []
                for (a, b) in zip(rows, rows.dropFirst()) {
                    dense.append(a)
                    let span = b[0]! - a[0]!
                    let steps = max(1, Int(ceil(span / 2)))
                    for i in 1..<steps {
                        let t = Float(i) / Float(steps)
                        dense.append(zip(a, b).map { lo, hi in
                            guard let lo, let hi else { return nil }
                            return lo + (hi - lo) * t
                        })
                    }
                }
                rows = dense + [rows.last!]
                heights = rows.map { $0[0]! }
            }
            var slices = [Slice](repeating: Slice(), count: heights.count)
            for rings in parts {
                try Self.measure(rings, heights: heights, slices: &slices)
            }
            // Keep an unmeasured endpoint as a neutral station; a rail beyond a cap cannot locate it.
            // Its nearest measured width is only a frame in which to blend the offsets to zero.
            let measured = slices.indices.filter { slices[$0].valid }
            guard !measured.isEmpty else { continue }
            result[name] = rows.indices.map { i in
                let y = heights[i]
                guard slices[i].valid else {
                    let nearest = measured.min { abs(heights[$0] - y) < abs(heights[$1] - y) }!
                    return Station(y: y, bounds: slices[nearest].bounds, offsets: .zero)
                }
                let b = slices[i].bounds, row = rows[i]
                let x = Self.edgeOffsets(lo: b.x, hi: b.y, targetLo: row[1], targetHi: row[2])
                let z = Self.edgeOffsets(lo: b.z, hi: b.w, targetLo: row[3], targetHi: row[4])
                return Station(y: y, bounds: b, offsets: [x.x, x.y, z.x, z.y])
            }
        }
        stations = result
    }

    private struct Slice {
        var lo = SIMD2<Float>(repeating: .infinity)
        var hi = SIMD2<Float>(repeating: -.infinity)
        var valid: Bool { lo.x <= hi.x }
        var bounds: SIMD4<Float> { [lo.x, hi.x, lo.y, hi.y] }
        mutating func include(_ point: SIMD3<Float>) {
            let xz = SIMD2(point.x, point.z)
            lo = simd_min(lo, xz)
            hi = simd_max(hi, xz)
        }
    }

    /// Intersections with all triangle edges include extrema along sloping parts, between authored
    /// rings, and on nonplanar end caps. Use the same face triangulation as the rendered loft.
    private static func measure(_ rings: [[SIMD3<Float>]], heights: [Float], slices: inout [Slice]) throws {
        guard let width = rings.first?.count, width >= 3, rings.count >= 2,
              rings.count <= Int(Int32.max) / width / 4,
              rings.allSatisfy({ $0.count == width && $0.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite } })
        else { throw ProcGraph.EditError("Invalid section geometry for elevation fit") }
        var faces: [[Int32]] = []
        for row in 0..<(rings.count - 1) {
            for col in 0..<width {
                let a = Int32(row * width + col), b = Int32(row * width + (col + 1) % width)
                faces.append([a, b, b + Int32(width), a + Int32(width)])
            }
        }
        let points = rings.flatMap { $0 }
        faces.append(Array((0..<Int32(width)).reversed()))
        faces.append(Array(Int32(points.count - width)..<Int32(points.count)))
        let mesh = EditMesh(positions: points, faces: faces)
        let triangles = mesh.triangles().corners
        func point(_ i: Int) -> SIMD3<Float> { points[Int(mesh.cornerVerts[Int(triangles[i])])] }
        for index in stride(from: 0, to: triangles.count, by: 3) {
            var a = point(index + 2)
            for j in 0..<3 {
                let b = point(index + j)
                let low = min(a.y, b.y), high = max(a.y, b.y)
                var i = Self.lowerBound(in: heights, value: low, key: { $0 })
                while i < heights.count, heights[i] <= high {
                    if a.y == b.y {
                        slices[i].include(a)
                        slices[i].include(b)
                    } else {
                        let t = (heights[i] - a.y) / (b.y - a.y)
                        slices[i].include(a + (b - a) * t)
                    }
                    i += 1
                }
                a = b
            }
        }
    }

    private static func edgeOffsets(lo: Float, hi: Float, targetLo: Float?, targetHi: Float?) -> SIMD2<Float> {
        let width = hi - lo
        // A collapsed tip supplies no stable width to fit. Limit extrapolation on narrow contact features.
        guard width >= 1, targetLo != nil || targetHi != nil else { return .zero }
        let desiredLo = targetLo ?? lo, desiredHi = targetHi ?? hi
        guard desiredHi >= desiredLo else { return .zero }
        let fittedWidth = min(max(desiredHi - desiredLo, width * 0.25), width * 4)
        if targetLo == nil { return [0, fittedWidth - width] }
        if targetHi == nil { return [width - fittedWidth, 0] }
        let center = (desiredLo + desiredHi) * 0.5
        return [center - fittedWidth * 0.5 - lo, center + fittedWidth * 0.5 - hi]
    }

    private static func lowerBound<T>(in values: [T], value: Float, key: (T) -> Float) -> Int {
        var first = 0, end = values.count
        while first < end {
            let mid = first + (end - first) / 2
            if key(values[mid]) < value { first = mid + 1 } else { end = mid }
        }
        return first
    }

    func fitted(_ rings: [[SIMD3<Float>]], family: String) -> [[SIMD3<Float>]] {
        guard let rows = stations[family], let first = rows.first, let last = rows.last else { return rings }
        return rings.map { ring in
            ring.map { p in
                guard p.y >= first.y, p.y <= last.y else { return p }
                let upper = Self.lowerBound(in: rows, value: p.y, key: { $0.y })
                let a = rows[max(0, upper - 1)], b = rows[upper]
                let t = a.y == b.y ? 0 : (p.y - a.y) / (b.y - a.y)
                let limits = a.bounds + (b.bounds - a.bounds) * t
                let shift = a.offsets + (b.offsets - a.offsets) * t
                func corrected(_ v: Float, _ i: Int) -> Float {
                    let width = limits[i + 1] - limits[i]
                    guard width > 0 else { return v }
                    let u = min(1, max(0, (v - limits[i]) / width))
                    return v + shift[i] + (shift[i + 1] - shift[i]) * u
                }
                return SIMD3(corrected(p.x, 0), p.y, corrected(p.z, 2))
            }
        }
    }

    /// Span the exposed gap between the pelvis lip and the breastplate tip with the flexible
    /// sleeve. Leave the cover just proud of the sleeve at their common drawn perimeter.
    func waistSleeve(_ rings: [[SIMD3<Float>]]) -> [[SIMD3<Float>]] {
        guard let rows = stations["trunk"], !rows.isEmpty else { return rings }
        return rings.map { ring in
            guard let p = ring.first, p.y < 1180 else { return ring }
            let y = p.y - 30 * min(1, max(0, (1170 - p.y) / 42))
            let weight = min(1, max(0, (y - 1095) / 16), max(0, (1180 - y) / 34))
            let i = Self.lowerBound(in: rows, value: y, key: { $0.y })
            guard i > 0, i < rows.count else { return ring }
            let a = rows[i - 1], b = rows[i]
            let t = (y - a.y) / (b.y - a.y)
            let bounds = (a.bounds + a.offsets) * (1 - t) + (b.bounds + b.offsets) * t
            let halfWidth = ring.map { abs($0.x) }.max()!, near = ring.map(\.z).max()!, far = ring.map(\.z).min()!
            guard halfWidth > 0, near > far else { return ring }
            return ring.map { p in
                let x = p.x * (1 + weight * ((bounds.y - 3) / halfWidth - 1))
                let z = p.z + weight * (p.z - far) / (near - far) * (bounds.w - 3 - near)
                return SIMD3(x, y + p.y - ring[0].y, z)
            }
        }
    }
}
