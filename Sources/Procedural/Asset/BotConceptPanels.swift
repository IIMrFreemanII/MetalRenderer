import simd

extension BotConceptDesign.Part {
    private func edgeSample(_ edge: [Point], _ fraction: Float) -> Point {
        let k = min(max(0, fraction), 1) * Float(edge.count - 1)
        let i = min(Int(k), edge.count - 2)
        return edge[i] + (edge[i+1] - edge[i]) * (k - Float(i))
    }

    /// The 14 mm shoulder deck bridges the top breastplate stations to the prescribed collar
    /// interface. Its inside and outside arcs use the same longitude indexing as the main panel.
    func collarDeck(seams: [BotConceptDesign.Interfaces.Seam]) throws -> [[Point]]? {
        guard id == "breastplate" else { return nil }
        guard let edge = seams.first(where: { $0.id == "collar_breastplate" })?.edge_b_mm, edge.count >= 2,
              let top = construction.stations?.last else { throw ProcGraph.EditError("Missing collar deck interface") }
        let c = construction.center, s = construction.size
        let width = top[3], depth = top[4]
        let y = c.y + s.y*(top[0]-0.5), far = c.z + top[2] - depth/2
        let outer = (0...16).map { i -> Point in
            let a = Float.pi * (Float(i)/16 - 0.5)
            return [c.x + top[1] + width/2*sin(a), y, far + depth*cos(a)]
        }
        let inner = (0...16).map { edgeSample(edge, Float($0)/16) }
        return [inner, outer].map { arc in arc + arc.reversed().map { $0 - Point(0, 0, 3) } }
    }

    /// Seat each lamp on its assembled panel. Its tabulated center locates the mounting site;
    /// the visible diffuser follows the fitted panel even where the contour guides changed it.
    func seatedLamp(_ sections: [[Point]], on panel: [[Point]]) -> [[Point]] {
        sections.map { ring in
            let center = ring.reduce(Point.zero, +) / Float(ring.count)
            return ring.map { p in
                guard let z = frontSurface(p.x, p.y, panel: panel) else { return p }
                return [p.x, p.y, z + (p.z-center.z) + 0.3]
            }
        }
    }

    /// A simplified inner housing terminates behind the fitted cover across the service opening.
    /// This preserves the rim and prevents the dark support showing through the smoked visor or chest.
    func recessFrame(_ sections: [[Point]], behind panel: [[Point]]) -> [[Point]] {
        sections.map { ring in
            ring.map { p in
                guard let z = frontSurface(p.x, p.y, panel: panel) else { return p }
                return [p.x, p.y, min(p.z, z - 4)]
            }
        }
    }

    private func frontSurface(_ x: Float, _ y: Float, panel: [[Point]]) -> Float? {
        var front: Float?
        let q = SIMD2(x, y)
        func hit(_ a: Point, _ b: Point, _ c: Point) {
            func cross(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float { a.x*b.y - a.y*b.x }
            let a2 = SIMD2(a.x, a.y), e = SIMD2(b.x-a.x, b.y-a.y), f = SIMD2(c.x-a.x, c.y-a.y)
            let det = cross(e, f)
            guard abs(det) > 1e-5 else { return }
            let u = cross(q-a2, f) / det, v = cross(e, q-a2) / det
            if u >= 0 && v >= 0 && u+v <= 1 {
                let z = a.z + (b.z-a.z)*u + (c.z-a.z)*v
                front = max(front ?? z, z)
            }
        }
        for (lo, hi) in zip(panel, panel.dropFirst()) {
            for a in lo.indices {
                let b = (a+1) % lo.count
                hit(lo[a], lo[b], hi[b])
                hit(lo[a], hi[b], hi[a])
            }
        }
        return front
    }
}
