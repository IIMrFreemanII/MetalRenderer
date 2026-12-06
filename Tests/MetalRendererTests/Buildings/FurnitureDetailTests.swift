import XCTest
@testable import Buildings
import EngineCore

final class FurnitureDetailTests: XCTestCase {
    private func make(_ kind: FurnitureItem.Kind, width: Float, depth: Float) -> FurnitureItem {
        var rng = SplitMix64(seed: 17)
        return FurnitureItem.make(kind, width: width, depth: depth, rng: &rng, clutter: 0)
    }

    func testChairLegInsetsAndTaperedBases() throws {
        for (w, d): (Float, Float) in [(0.5, 0.48), (0.86, 0.73)] {
            let legs = make(.chair, width: w, depth: d).boxes.filter { $0.lo.y == 0 }
            XCTAssertEqual(legs.count, 4)
            let origins: [(Float, Float)] = [(0.02, 0.02), (w - 0.055, 0.02),
                                              (0.02, d - 0.055), (w - 0.055, d - 0.055)]
            for (leg, (x, z)) in zip(legs, origins) {
                XCTAssertEqual(leg.lo.x, x, accuracy: 1e-6)
                XCTAssertEqual(leg.lo.z, z, accuracy: 1e-6)
                XCTAssertEqual(leg.hi.x - leg.lo.x, 0.035, accuracy: 1e-6)
                XCTAssertEqual(leg.hi.z - leg.lo.z, 0.035, accuracy: 1e-6)
                XCTAssertEqual(leg.hi.y, 0.43)
            }
            let chair = make(.officeChair, width: w, depth: d)
            let base = try XCTUnwrap(chair.cylinders.first)
            XCTAssertEqual(base.base, [w / 2, 0, d / 2])
            XCTAssertEqual(base.radius, 0.28)
            XCTAssertEqual(base.top, 0.05)
            XCTAssertEqual(base.segments, 5)

            let lamp = make(.nightstand, width: w, depth: d)
            let shade = try XCTUnwrap(lamp.cylinders.first { $0.role == .shade })
            XCTAssertEqual(shade.base, [w / 2, 0.66, d / 2])
            XCTAssertEqual(shade.radius, 0.13)
            XCTAssertEqual(shade.top, 0.09)
            XCTAssertEqual(shade.segments, 12)
        }
    }

    func testPlantLeavesShareEdgesAndOnlyPotCollides() throws {
        for kind: FurnitureItem.Kind in [.plant, .tallPlant] {
            let plant = make(kind, width: 1, depth: 0.8)
            let pot = try XCTUnwrap(plant.cylinders.first { $0.role == .pot })
            let radius: Float = kind == .plant ? 0.14 : 0.2
            XCTAssertEqual(pot.top, radius)
            XCTAssertEqual(pot.radius, radius * 0.8)
            XCTAssertEqual(plant.collisionBoxes.map { $0.lo }, [[0.5 - radius, 0, 0.4 - radius]])
            XCTAssertEqual(plant.collisionBoxes.map { $0.hi }, [[0.5 + radius, pot.height, 0.4 + radius]])
            let leaves = plant.triangles
            XCTAssertEqual(leaves.count, kind == .plant ? 32 : 68)
            for leaf in 0..<(leaves.count / 2) {
                let lower = leaves[2 * leaf], upper = leaves[2 * leaf + 1]
                XCTAssertEqual(lower.role, .leaf)
                XCTAssertEqual(upper.role, .leaf)
                XCTAssertEqual(lower.b, upper.a)
                XCTAssertEqual(lower.c, upper.c)
                XCTAssertNotEqual(lower.a, upper.b)
            }
        }
    }

    func testCubicleCentersWCAndKeepsPanelColliders() {
        let wc = make(.wc, width: 0.45, depth: 0.68)
        let depth: Float = 1.4
        for width: Float in [0.85, 1.6] {
            let cubicle = make(.cubicle, width: width, depth: depth)
            XCTAssertEqual(cubicle.boxes.map { $0.role }, [.metal, .metal, .metal, .ceramic, .ceramic, .ceramic])
            let offset = SIMD3<Float>(width / 2 - 0.225, 0, 0)
            for (placed, local) in zip(cubicle.boxes.dropFirst(3), wc.boxes) {
                XCTAssertEqual(placed.lo, local.lo + offset)
                XCTAssertEqual(placed.hi, local.hi + offset)
                XCTAssertEqual(placed.faces, local.faces)
            }
            XCTAssertEqual(cubicle.collisionBoxes.map { $0.lo }, [.zero, [width - 0.03, 0, 0], [0, 0, depth - 0.03]])
            XCTAssertEqual(cubicle.collisionBoxes.map { $0.hi }, [[0.03, 2, depth], [width, 2, depth], [width * 0.35, 2, depth]])
        }
    }
}
