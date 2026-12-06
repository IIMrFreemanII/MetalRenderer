import simd

/// Builds indexed faces directly so neighbouring sections and caps share perimeter points.
enum LoftNode {
    static func validate(_ points: [SIMD3<Float>], width: Int, stripCaps: Bool = false) throws {
        guard width >= 3, points.count / width >= 2, points.count.isMultiple(of: width),
              points.count <= Int(Int32.max) / 4 else {
            throw ProcCookError("A loft needs at least two complete sections of three or more samples")
        }
        if stripCaps && !width.isMultiple(of: 2) {
            throw ProcCookError("Strip caps need matching outer and inner samples")
        }
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw ProcCookError("Loft samples must be finite")
        }
        var previousCenter: SIMD3<Double>?
        var previousNormal = SIMD3<Double>.zero
        for start in stride(from: 0, to: points.count, by: width) {
            let origin = SIMD3<Double>(points[start])
            var area = SIMD3<Double>.zero, sum = SIMD3<Double>.zero
            for i in 0..<width {
                let a = SIMD3<Double>(points[start + i]) - origin
                let b = SIMD3<Double>(points[start + (i + 1) % width]) - origin
                guard a != b else { throw ProcCookError("A loft perimeter has a repeated adjacent sample") }
                area += simd_cross(a, b)
                sum += a
            }
            guard area != .zero else { throw ProcCookError("A loft section must enclose an area") }
            let center = origin + sum / Double(width)
            if let previousCenter {
                let advance = center - previousCenter
                guard simd_dot(area, advance) >= 0, simd_dot(previousNormal, advance) >= 0 else {
                    throw ProcCookError("Loft perimeters must wind toward the next section")
                }
                guard !(0..<width).allSatisfy({ points[start + $0] == points[start - width + $0] }) else {
                    throw ProcCookError("Consecutive loft sections must be distinct")
                }
            }
            previousCenter = center
            previousNormal = area
        }
    }

    static func cook(_ c: ProcCook) throws -> ProcGeo {
        let points = c.param("points").points, width = c.int("columns")
        let capped = c.bool("caps"), stripCaps = capped && c.bool("stripcaps")
        try validate(points, width: width, stripCaps: stripCaps)
        var geo = ProcGeo()
        geo.P = points
        let rows = points.count / width
        for row in 0..<(rows - 1) {
            for col in 0..<width {
                let a = Int32(row * width + col), b = Int32(row * width + (col + 1) % width)
                geo.vertexPoint.append(contentsOf: [a, b, b + Int32(width), a + Int32(width)])
                geo.primStart.append(Int32(geo.vertexPoint.count))
            }
        }
        if stripCaps {
            // Close a curved sheet with local quads across its thickness. A polygon cap can
            // bridge the hollow side of a curved or nonplanar perimeter when triangulated.
            let last = Int32(points.count - width)
            for i in 0..<(Int32(width) / 2 - 1) {
                let opposite = Int32(width) - 1 - i
                geo.vertexPoint.append(contentsOf: [opposite, opposite - 1, i + 1, i])
                geo.primStart.append(Int32(geo.vertexPoint.count))
                geo.vertexPoint.append(contentsOf: [last + i, last + i + 1, last + opposite - 1, last + opposite])
                geo.primStart.append(Int32(geo.vertexPoint.count))
            }
        } else if capped {
            geo.vertexPoint.append(contentsOf: (0..<Int32(width)).reversed())
            geo.primStart.append(Int32(geo.vertexPoint.count))
            geo.vertexPoint.append(contentsOf: Int32(points.count - width)..<Int32(points.count))
            geo.primStart.append(Int32(geo.vertexPoint.count))
        }
        geo.primClosed = Array(repeating: true, count: geo.primCount)
        geo.syncCounts()
        return geo
    }
}
