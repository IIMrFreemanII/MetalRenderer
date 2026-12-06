import XCTest
@testable import Buildings
import EngineCore

final class WardrobeTests: XCTestCase {
    func testDoorSeamsHandlesAndColliderFollowWidth() throws {
        // Centers in metres, including widths on either side of the third-door transition.
        let layouts: [(width: Float, seams: [Float], handles: [Float])] = [
            (0.8, [0.4], [0.272, 0.528]),
            (1.49, [0.745], [0.5066, 0.9834]),
            (1.5, [0.5, 1], [0.34, 0.66, 1.34]),
            (2, [0.5, 1, 1.5], [0.34, 0.66, 1.34, 1.66]),
        ]
        let depth: Float = 0.6
        for (width, seams, handles) in layouts {
            let context = "wardrobe width \(width)"
            var rng = SplitMix64(seed: 0)
            let wardrobe = FurnitureItem.make(.wardrobe, width: width, depth: depth, rng: &rng, clutter: 1)
            XCTAssertEqual(wardrobe.size, [width, 2.05, depth], context)
            XCTAssertTrue(wardrobe.cylinders.isEmpty && wardrobe.triangles.isEmpty, context)
            XCTAssertEqual(wardrobe.boxes.count, 1 + seams.count + handles.count, context)

            let cabinet = try XCTUnwrap(wardrobe.boxes.first, context)
            XCTAssertEqual(cabinet.role, .wood, context)
            XCTAssertEqual(cabinet.lo, .zero, context)
            XCTAssertEqual(cabinet.hi, wardrobe.size, context)
            XCTAssertEqual(cabinet.faces, [.sides, .top], context)

            let seamBoxes = wardrobe.boxes.dropFirst().prefix(seams.count)
            for (box, center) in zip(seamBoxes, seams) {
                XCTAssertEqual(box.role, .woodDark, context)
                XCTAssertEqual(box.faces, [.front, .left, .right], context)
                XCTAssertEqual(box.lo.x, center - 0.006, accuracy: 0.000001, context)
                XCTAssertEqual(box.hi.x, center + 0.006, accuracy: 0.000001, context)
                XCTAssertEqual(box.lo.y, 0.05, context)
                XCTAssertEqual(box.hi.y, 2, context)
                XCTAssertEqual(box.lo.z, depth, context)
                XCTAssertEqual(box.hi.z, depth + 0.008, context)
            }
            let handleBoxes = wardrobe.boxes.dropFirst(1 + seams.count)
            for (box, center) in zip(handleBoxes, handles) {
                XCTAssertEqual(box.role, .chrome, context)
                XCTAssertEqual(box.faces, [.front, .left, .right, .top, .bottom], context)
                XCTAssertEqual(box.lo.x, center - 0.01, accuracy: 0.000001, context)
                XCTAssertEqual(box.hi.x, center + 0.01, accuracy: 0.000001, context)
                XCTAssertEqual(box.lo.y, 1, context)
                XCTAssertEqual(box.hi.y, 1.25, context)
                XCTAssertEqual(box.lo.z, depth, context)
                XCTAssertEqual(box.hi.z, depth + 0.025, context)
            }

            let colliders = wardrobe.collisionBoxes
            XCTAssertEqual(colliders.count, 1, context)
            let bounds = try XCTUnwrap(colliders.first, context)
            XCTAssertEqual(bounds.lo, .zero, context)
            XCTAssertEqual(bounds.hi, [width, 2.05, depth + 0.025], context)
        }
    }
}
