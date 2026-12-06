import XCTest
@testable import Buildings
import EngineCore

final class CoffeeTableTests: XCTestCase {
    func testSeededRecipePreservesPartsAndNextRandomDraw() throws {
        // The optional pieces and next SplitMix64 values from the original recipe.
        let cases: [(seed: UInt64, clutter: Float, book: FurnitureItem.Role?, cup: Bool, next: UInt64)] = [
            (0, 0, nil, false, 0x06c4_5d18_8009_454f),
            (1, 0.5, nil, false, 0xf893_a2ee_fb32_555e),
            (0, 0.5, nil, true, 0x06c4_5d18_8009_454f),
            (3, 0.5, .book1, false, 0x12a7_64fb_66ab_c9cf),
            (10, 0.5, .book2, true, 0xd77e_91a2_49eb_9308),
            (0, 1, .book0, true, 0xf88b_b8a8_724c_81ec),
        ]
        for (width, depth): (Float, Float) in [(1, 0.55), (1.45, 0.75)] {
            for sample in cases {
                let context = "width \(width), depth \(depth), seed \(sample.seed), clutter \(sample.clutter)"
                var rng = SplitMix64(seed: sample.seed)
                let table = FurnitureItem.make(.coffeeTable, width: width, depth: depth, rng: &rng, clutter: sample.clutter)
                XCTAssertEqual(rng.nextUInt64(), sample.next, context)
                XCTAssertEqual(table.size, [width, 0.42, depth], context)
                XCTAssertTrue(table.triangles.isEmpty, context)
                assertBoxes(table, width: width, depth: depth, book: sample.book, context: context)
                XCTAssertEqual(table.cylinders.count, sample.cup ? 1 : 0, context)
                if sample.cup {
                    let cup = try XCTUnwrap(table.cylinders.first, context)
                    XCTAssertEqual(cup.role, .ceramic, context)
                    XCTAssertEqual(cup.base, [width * 0.7, 0.42, depth * 0.5], context)
                    XCTAssertEqual(cup.radius, 0.045, context)
                    XCTAssertNil(cup.top, context)
                    XCTAssertEqual(cup.height, 0.09, context)
                    XCTAssertEqual(cup.segments, 10, context)
                }
                let colliders = try XCTUnwrap(table.colliders, context)
                XCTAssertEqual(colliders.count, 1, context)
                let collider = try XCTUnwrap(colliders.first, context)
                XCTAssertEqual(collider.lo, .zero, context)
                XCTAssertEqual(collider.hi, [width, 0.42, depth], context)
            }
        }
    }

    private func assertBoxes(_ table: FurnitureItem, width: Float, depth: Float,
                             book: FurnitureItem.Role?, context: String) {
        typealias Box = (role: FurnitureItem.Role, lo: SIMD3<Float>, hi: SIMD3<Float>, faces: MeshBuilder.Faces)
        var expected: [Box] = [(.wood, [0, 0.38, 0], [width, 0.42, depth], .all)]
        let inset: Float = 0.04, leg: Float = 0.045
        for z in [inset, depth - inset - leg] {
            for x in [inset, width - inset - leg] {
                expected.append((.wood, [x, 0, z], [x + leg, 0.38, z + leg], [.sides, .top]))
            }
        }
        if let book {
            expected.append((book, [width * 0.2, 0.42, depth * 0.3],
                             [width * 0.2 + 0.24, 0.45, depth * 0.3 + 0.17], .all))
        }
        XCTAssertEqual(table.boxes.count, expected.count, context)
        for (actual, wanted) in zip(table.boxes, expected) {
            XCTAssertEqual(actual.role, wanted.role, context)
            XCTAssertEqual(actual.lo, wanted.lo, context)
            XCTAssertEqual(actual.hi, wanted.hi, context)
            XCTAssertEqual(actual.faces, wanted.faces, context)
        }
    }
}
