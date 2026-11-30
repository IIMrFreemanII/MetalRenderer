import Foundation
import simd
import EngineCore
import Physics

/// The shapes of the `all` and `heldOut` mixes (PileMix): every collider kind, and the cells and meshes no training
/// sees. Sizes are drawn on a log scale over the classic shapes' range (sides of 5 to 60 cm).
extension PileScene {
    private static func logRange(_ lo: Float, _ hi: Float, _ rng: inout SplitMix64) -> Float { exp(rng.range(log(lo), log(hi))) }

    /// One of the eight kinds, each as likely: box, sphere, cylinder, capsule, cone, torus, a Voronoi cell, a rock.
    static func anyShape(_ rng: inout SplitMix64) -> PileShape {
        switch rng.int(8) {
        case 0:
            return .box(halfExtents: SIMD3(logRange(0.05, 0.6, &rng), logRange(0.05, 0.6, &rng), logRange(0.05, 0.6, &rng)) / 2)
        case 1:
            return .sphere(radius: logRange(0.05, 0.6, &rng) / 2)
        case 2:
            return .cylinder(halfHeight: logRange(0.03, 0.4, &rng), radius: logRange(0.05, 0.6, &rng) / 2)
        case 3:
            return .capsule(halfLength: logRange(0.02, 0.3, &rng), radius: logRange(0.05, 0.5, &rng) / 2)
        case 4:
            let bottom = logRange(0.05, 0.6, &rng) / 2
            return .cone(halfHeight: logRange(0.03, 0.3, &rng), bottom: bottom, top: bottom * rng.range(0, 0.8))
        case 5:
            let major = logRange(0.04, 0.25, &rng)
            return .torus(major: major, minor: major * rng.range(0.2, 0.6))
        case 6:
            return voronoiCell(&rng, size: logRange(0.05, 0.6, &rng))
        default:
            return .volume(index: rng.int(volumes.training), scale: logRange(0.05, 0.6, &rng) / 2)
        }
    }

    /// A shard cell or a bent lump, each as likely.
    static func heldOutShape(_ rng: inout SplitMix64) -> PileShape {
        if rng.int(2) == 0 { return shardCell(&rng, size: logRange(0.05, 0.6, &rng)) }
        return .volume(index: volumes.training + rng.int(volumes.grids.count - volumes.training), scale: logRange(0.05, 0.6, &rng) / 2)
    }

    // MARK: Cells

    /// A Voronoi cell (as a fracture's pieces are, FracturePatterns): a site at the origin of a box of random
    /// proportions, cut by the bisectors with 6 to 13 neighbours around it; its box's longest side `size`.
    static func voronoiCell(_ rng: inout SplitMix64, size: Float) -> PileShape {
        let half = SIMD3(rng.range(0.5, 1), rng.range(0.5, 1), rng.range(0.5, 1))
        var cell = ConvexCell(box: -half, half)
        for k in 0..<(6 + rng.int(8)) {
            let n = randomDirection(&rng), d = rng.range(0.6, 1.6)
            // (the bisector of the origin and n d: n . p <= d / 2)
            if let c = cell.clipped(by: SIMD4(n, d / 2), tag: Int32(k)) { cell = c }
        }
        return shape(of: cell, size: size)
    }

    /// A shard: a box of random proportions cut by 3 to 5 planes through points near its middle, keeping the side the
    /// origin is on: wedges and slivers, unlike a Voronoi cell's rounder pieces.
    static func shardCell(_ rng: inout SplitMix64, size: Float) -> PileShape {
        let half = SIMD3(rng.range(0.3, 1), rng.range(0.3, 1), rng.range(0.3, 1))
        var cell = ConvexCell(box: -half, half)
        for k in 0..<(3 + rng.int(3)) {
            let n = randomDirection(&rng), d = rng.range(0.05, 0.3) * simd_reduce_min(half)
            if let c = cell.clipped(by: SIMD4(n, d), tag: Int32(k)) { cell = c }
        }
        return shape(of: cell, size: size)
    }

    /// `cell` moved so its corners' mean is the origin and scaled so its box's longest side is `size`.
    private static func shape(of cell: ConvexCell, size: Float) -> PileShape {
        let corners = cell.vertices
        let mean = corners.reduce(SIMD3<Float>.zero, +) / Float(max(corners.count, 1))
        let s = size / max(cell.size, 1e-6)
        // A plane (n, d) moved by -mean and scaled by s: n . p <= s (d - n . mean).
        let planes = cell.planes { _ in true }.map { p in SIMD4(p.x, p.y, p.z, s * (p.w - dot(SIMD3(p.x, p.y, p.z), mean))) }
        let b = cell.bounds
        return .cell(planes: planes, lo: s * (b.lo - mean), hi: s * (b.hi - mean))
    }

    private static func randomDirection(_ rng: inout SplitMix64) -> SIMD3<Float> {
        while true {
            let v = SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1))
            let l = length(v)
            if l > 0.1 && l <= 1 { return v / l }
        }
    }

    // MARK: Meshes

    /// The meshes' distance grids a volume shape names: the first `training` are rocks (an icosphere pushed in and out
    /// by a few smooth waves, squashed), the rest held out (bent lumps: rougher waves and a bend, clearly concave).
    /// Each mesh is scaled to a bounding radius of 1 about its origin; `bounds` are its corners' box (in that space).
    /// Made once (the grids are baked through the GeneratedCache) and the same on every run.
    package struct Volumes {
        package let grids: [SDFVolume]
        /// The meshes they were baked from (scaled as the grids are): for the reference solver's exact geometry.
        package let meshes: [MeshGeometry]
        package let bounds: [(lo: SIMD3<Float>, hi: SIMD3<Float>)]
        package let training: Int
    }

    package static let volumes: Volumes = {
        var meshes: [MeshGeometry] = []
        for seed in 0..<6 { meshes.append(rock(seed: UInt64(seed), bent: false)) }
        for seed in 0..<3 { meshes.append(rock(seed: 1000 + UInt64(seed), bent: true)) }
        let grids = meshes.map { SDFVolume.cached($0, resolution: 48) }
        let bounds = meshes.map { m -> (lo: SIMD3<Float>, hi: SIMD3<Float>) in
            (m.positions.reduce(SIMD3(repeating: Float.infinity)) { simd_min($0, $1) },
             m.positions.reduce(SIMD3(repeating: -Float.infinity)) { simd_max($0, $1) })
        }
        return Volumes(grids: grids, meshes: meshes, bounds: bounds, training: 6)
    }()

    /// A rock (or, `bent`, a lump): an icosphere's points moved along their direction by a sum of waves over the
    /// sphere, then scaled along its axes (and bent along x), then scaled to a bounding radius of 1.
    static func rock(seed: UInt64, bent: Bool) -> MeshGeometry {
        var rng = SplitMix64(seed: 0x524F_434B_0000 ^ seed)
        var mesh = MeshShapes.icosphere(subdivisions: 3)
        let waves = (0..<(bent ? 6 : 4)).map { _ in
            (direction: randomDirection(&rng), frequency: bent ? rng.range(3, 6) : rng.range(1, 2.5),
             phase: rng.range(0, 2 * .pi), amplitude: bent ? rng.range(0.04, 0.09) : rng.range(0.05, 0.12))
        }
        let squash = SIMD3(1, rng.range(0.5, 1), rng.range(0.35, 1))
        let bend = bent ? rng.range(0.5, 0.9) : 0
        var reach: Float = 0
        for i in mesh.positions.indices {
            let u = mesh.positions[i]
            var r: Float = 1
            for w in waves { r += w.amplitude * sin(w.frequency * dot(u, w.direction) * .pi + w.phase) }
            var p = u * r * squash
            p.y += bend * (p.x * p.x - 0.3)
            mesh.positions[i] = p
            reach = max(reach, length(p))
        }
        for i in mesh.positions.indices { mesh.positions[i] /= reach }
        return mesh
    }
}
