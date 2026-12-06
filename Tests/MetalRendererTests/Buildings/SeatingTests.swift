import XCTest
@testable import Buildings
import EngineCore

final class SeatingTests: XCTestCase {
    func testCushionsFitBetweenArmsAsWidthChanges() throws {
        let layouts: [(FurnitureItem.Kind, Float, Int)] = [
            (.armchair, 0.85, 1), (.armchair, 2.3, 1),
            (.sofa, 1.6, 2), (.sofa, 2.26, 2), (.sofa, 2.28, 3), (.sofa, 2.93, 4),
        ]
        let depth: Float = 0.92
        for (kind, width, seatCount) in layouts {
            let context = "\(kind) at width \(width)"
            var rng = SplitMix64(seed: 17)
            let item = FurnitureItem.make(kind, width: width, depth: depth, rng: &rng, clutter: 1)
            XCTAssertEqual(item.size, [width, 0.82, depth], context)
            XCTAssertTrue(item.cylinders.isEmpty && item.triangles.isEmpty, context)
            XCTAssertEqual(item.boxes.count, 4 + seatCount, context)

            let frame: [(SIMD3<Float>, SIMD3<Float>)] = [
                (.zero, [width, 0.82, 0.22]),
                ([0, 0, 0.22], [0.16, 0.6, depth]),
                ([width - 0.16, 0, 0.22], [width, 0.6, depth]),
                ([0.16, 0, 0.22], [width - 0.16, 0.24, depth]),
            ]
            for (box, bounds) in zip(item.boxes, frame) {
                XCTAssertEqual(box.role, .fabric, context)
                XCTAssertEqual(box.faces, [.sides, .top], context)
                XCTAssertEqual(box.lo, bounds.0, context)
                XCTAssertEqual(box.hi, bounds.1, context)
            }

            let cushions = item.boxes.dropFirst(frame.count)
            let first = try XCTUnwrap(cushions.first, context)
            let last = try XCTUnwrap(cushions.last, context)
            XCTAssertEqual(first.lo.x - 0.16, 0.01, accuracy: 1e-6, context)
            XCTAssertEqual(width - 0.16 - last.hi.x, 0.01, accuracy: 1e-6, context)
            for (left, right) in zip(cushions, cushions.dropFirst()) {
                XCTAssertEqual(right.lo.x - left.hi.x, 0.02, accuracy: 1e-6, context)
            }
            for cushion in cushions {
                XCTAssertEqual(cushion.role, .cushion, context)
                XCTAssertEqual(cushion.faces, [.left, .right, .front, .top], context)
                XCTAssertEqual(cushion.hi.x - cushion.lo.x, first.hi.x - first.lo.x, accuracy: 1e-6, context)
                XCTAssertEqual(cushion.lo.y, 0.24, context)
                XCTAssertEqual(cushion.hi.y, 0.42, context)
                XCTAssertEqual(cushion.lo.z, 0.24, context)
                XCTAssertEqual(cushion.hi.z, depth - 0.02, context)
            }

            let bounds = item.collisionBoxes
            XCTAssertEqual(bounds.count, 1, context)
            let collider = try XCTUnwrap(bounds.first, context)
            XCTAssertEqual(collider.lo, .zero, context)
            XCTAssertEqual(collider.hi, item.size, context)
            XCTAssertEqual(item.pushable, kind == .armchair, context)
            XCTAssertEqual(item.mass, kind == .armchair ? 18 : 5, context)
        }
    }
}
