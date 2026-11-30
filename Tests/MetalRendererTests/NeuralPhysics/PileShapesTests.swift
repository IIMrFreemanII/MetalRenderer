import XCTest
import simd
@testable import EngineCore
@testable import Physics
@testable import NeuralPhysics

/// PileShapes.swift and PileScene's mixes: the `all` mix has every collider kind, `heldOut` only shard cells and
/// held-out meshes, `classic` only the three the networks know; the cells hold their origin; the meshes' grids are
/// baked; each mix's world steps the solver without a body breaking.
final class PileShapesTests: XCTestCase {
    func testTheMixesShapes() {
        var all = Set<String>(), held = Set<String>(), classic = Set<String>()
        for seed in UInt64(0)..<6 {
            all.formUnion(PileScene.spec(seed: 300_000 + seed, far: false, mix: .all).bodies.map(\.shape.kindName))
            held.formUnion(PileScene.spec(seed: 300_000 + seed, far: false, mix: .heldOut).bodies.map(\.shape.kindName))
            classic.formUnion(PileScene.spec(seed: 300_000 + seed, far: false).bodies.map(\.shape.kindName))
        }
        XCTAssertEqual(all, ["box", "sphere", "cylinder", "capsule", "cone", "torus", "cell", "volume"])
        XCTAssertEqual(held, ["cell", "volume"])
        XCTAssertEqual(classic, ["box", "sphere", "cylinder"])
        // Held-out meshes only in heldOut, training ones only in all.
        let v = PileScene.volumes
        for seed in UInt64(0)..<6 {
            for b in PileScene.spec(seed: 300_000 + seed, far: false, mix: .all).bodies {
                if case .volume(let i, _) = b.shape { XCTAssertLessThan(i, v.training) }
            }
            for b in PileScene.spec(seed: 300_000 + seed, far: false, mix: .heldOut).bodies {
                if case .volume(let i, _) = b.shape { XCTAssertGreaterThanOrEqual(i, v.training) }
            }
        }
    }

    /// The same seed and mix give the same spec; another mix gives the classic spec's kind and body count (the shapes'
    /// draws come first, the rest from where they leave the generator, so not its poses).
    func testSpecsAreDeterministic() {
        let a = PileScene.spec(seed: 4242, far: false, mix: .all), b = PileScene.spec(seed: 4242, far: false, mix: .all)
        XCTAssertEqual(a.bodies.count, b.bodies.count)
        for (x, y) in zip(a.bodies, b.bodies) {
            XCTAssertEqual(x.transform, y.transform)
            XCTAssertEqual(x.shape.kindName, y.shape.kindName)
            XCTAssertEqual(x.shape.boundingRadius, y.shape.boundingRadius)
        }
        XCTAssertEqual(a.bodies.count, PileScene.spec(seed: 4242, far: false).bodies.count)
        XCTAssertEqual(a.kind, PileScene.spec(seed: 4242, far: false).kind)
    }

    /// A cell holds its origin (every plane's d > 0), its normals are unit, its box holds its corners, and its longest
    /// side is the size asked for.
    func testCells() {
        var rng = SplitMix64(seed: 7)
        for k in 0..<40 {
            let shape = k % 2 == 0 ? PileScene.voronoiCell(&rng, size: 0.3) : PileScene.shardCell(&rng, size: 0.3)
            guard case .cell(let planes, let lo, let hi) = shape else { return XCTFail("not a cell") }
            XCTAssertGreaterThanOrEqual(planes.count, 4)
            for p in planes {
                XCTAssertEqual(length(SIMD3(p.x, p.y, p.z)), 1, accuracy: 1e-4)
                XCTAssertGreaterThan(p.w, 0, "the origin is inside")
            }
            XCTAssertEqual(simd_reduce_max(hi - lo), 0.3, accuracy: 1e-4)
            let most: Float = 0.3 * Float(3).squareRoot() + 1e-4
            XCTAssertLessThanOrEqual(shape.boundingRadius, most)
        }
    }

    /// Nine grids (six training, three held out), each mesh scaled to a bounding radius of 1, each grid negative at
    /// its mesh's middle and positive outside its box.
    func testVolumes() {
        let v = PileScene.volumes
        XCTAssertEqual(v.grids.count, 9)
        XCTAssertEqual(v.training, 6)
        for (i, mesh) in v.meshes.enumerated() {
            let reach = mesh.positions.map { length($0) }.max() ?? 0
            XCTAssertEqual(reach, 1, accuracy: 1e-5)
            let mid = (v.bounds[i].lo + v.bounds[i].hi) / 2
            XCTAssertLessThan(v.grids[i].distance(mid * 0.2), 0, "grid \(i): inside near its middle")
            XCTAssertGreaterThan(v.grids[i].distance(v.bounds[i].hi + 0.1), 0, "grid \(i): outside past its box")
        }
    }

    /// Each mix's world, stepped 120 steps by the solver (with its shots and blasts), keeps every body finite, above
    /// the floor and slower than 50 m/s.
    func testEachMixSteps() {
        for mix in PileMix.allCases {
            var spec = PileScene.spec(seed: 300_007, far: false, mix: mix)
            spec.grab = nil
            let world = PileScene.world(spec)
            for t in 0..<120 {
                PileScene.apply(spec, step: t, to: world)
                world.step()
            }
            for (i, b) in world.bodies.enumerated() where i < spec.bodies.count {
                let p = PhysicsMath.xyz(b.position), v = PhysicsMath.xyz(b.velocity)
                XCTAssertTrue(p.x.isFinite && p.y.isFinite && p.z.isFinite, "\(mix) body \(i) (\(spec.bodies[i].shape.kindName))")
                XCTAssertGreaterThan(p.y, -0.5, "\(mix) body \(i) (\(spec.bodies[i].shape.kindName)) fell through")
                XCTAssertLessThan(length(v), 50, "\(mix) body \(i) (\(spec.bodies[i].shape.kindName))")
            }
        }
    }
}
