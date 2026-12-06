// Orthographic measurements of the neutral BotConcept exterior, in construction millimetres.
import simd

struct BotConceptContour {
    let id: String
    let samples: [SIMD2<Float>]

    /// Shape-preserving cubic Hermite interpolation on cumulative chord length, as specified by
    /// the drawing. Sample the open observed arcs without bridging the hidden ends.
    init?(id: String, points: [SIMD2<Float>]) {
        var p: [SIMD2<Float>] = []
        for q in points where p.last != q { p.append(q) }
        guard p.count >= 2 else { return nil }
        self.id = id
        let h = zip(p, p.dropFirst()).map { simd_distance($0, $1) }
        let d = h.indices.map { (p[$0 + 1] - p[$0]) / h[$0] }
        var slopes = Array(repeating: SIMD2<Float>.zero, count: p.count)
        if p.count == 2 {
            slopes = [d[0], d[0]]
        } else {
            for c in 0..<2 {
                func end(_ h0: Float, _ h1: Float, _ d0: Float, _ d1: Float) -> Float {
                    let m = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
                    if m * d0 <= 0 { return 0 }
                    if d0 * d1 < 0 && abs(m) > 3 * abs(d0) { return 3 * d0 }
                    return m
                }
                slopes[0][c] = end(h[0], h[1], d[0][c], d[1][c])
                let last = h.count - 1
                slopes[p.count - 1][c] = end(h[last], h[last-1], d[last][c], d[last-1][c])
                for i in 1..<p.count-1 {
                    let a = d[i-1][c], b = d[i][c]
                    if a * b > 0 {
                        let w1 = 2 * h[i] + h[i-1], w2 = h[i] + 2 * h[i-1]
                        slopes[i][c] = (w1 + w2) / (w1/a + w2/b)
                    }
                }
            }
        }
        var sampled = [p[0]]
        for i in h.indices {
            let n = max(1, Int(ceil(h[i] / 2)))
            for j in 1...n {
                let t = Float(j) / Float(n), u = 1 - t
                let a = p[i] * ((1 + 2*t) * u*u) + slopes[i] * (h[i] * t*u*u)
                let b = p[i+1] * (t*t * (3 - 2*t)) - slopes[i+1] * (h[i] * t*t*u)
                sampled.append(a + b)
            }
        }
        self.samples = sampled
    }

    /// Horizontal intersections at a station. A guide may turn around the crown and describe
    /// both sides of a ring, or end halfway along an occluded flank and describe only one.
    func crossings(at station: Float, along axis: Int = 1) -> [Float] {
        var x: [Float] = []
        let perp = 1 - axis
        for (p, q) in zip(samples, samples.dropFirst()) {
            let p0 = p[axis], p1 = q[axis]
            if station >= min(p0, p1), station <= max(p0, p1), p1 != p0 {
                x.append(p[perp] + (q[perp] - p[perp]) * ((station - p0) / (p1 - p0)))
            }
        }
        return x
    }
}
