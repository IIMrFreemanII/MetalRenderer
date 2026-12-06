import XCTest
@testable import Buildings
import EngineCore

final class FurnitureClutterTests: XCTestCase {
    // Counts and next random draws captured from the original recipes at seed 17.
    func testTableSettingsAndLegs() throws {
        let cases: [(FurnitureItem.Kind, Float, Int, UInt64)] = [
            (.meetingTable, 1, 0, 9_260_656_408_219_841_379),
            (.diningTable, 0.5, 2, 6_056_616_057_409_641_356),
            (.diningTable, 1, 4, 318_372_821_541_199_966),
        ]
        for (kind, clutter, settings, next) in cases {
            var rng = SplitMix64(seed: 17)
            let table = FurnitureItem.make(kind, width: 2.4, depth: 0.8, rng: &rng, clutter: clutter)
            XCTAssertEqual(rng.nextUInt64(), next)
            let top = try XCTUnwrap(table.boxes.first)
            XCTAssertEqual(top.lo, [0, 0.72, 0])
            XCTAssertEqual(top.hi, [2.4, 0.76, 0.8])
            XCTAssertEqual(table.boxes.count, 5)
            for leg in table.boxes.dropFirst() {
                XCTAssertEqual(leg.hi.x - leg.lo.x, 0.06, accuracy: 1e-6)
                XCTAssertEqual(leg.hi.y, top.lo.y)
            }
            XCTAssertEqual(table.cylinders.count, settings * 2)
            for (index, dish) in table.cylinders.enumerated() {
                let plate = index.isMultiple(of: 2)
                let x = 0.3 + Float(index / 2) * 0.6
                XCTAssertEqual(dish.role, plate ? .ceramic : .glass)
                XCTAssertEqual(dish.segments, plate ? 14 : 8)
                XCTAssertEqual(dish.base, [plate ? x : x + 0.15, top.hi.y, plate ? 0.22 : 0.12])
            }
            let collider = try XCTUnwrap(table.collisionBoxes.first)
            XCTAssertEqual(collider.lo, .zero)
            XCTAssertEqual(collider.hi, top.hi)
        }
    }

    func testShelfContentsAndNextRandomDraw() {
        let cases: [(FurnitureItem.Kind, Float, Float, Int, Int, UInt64)] = [
            (.bookcase, 0.8, 1.9, 6, 154, 4_923_914_048_005_523_539),
            (.rack, 0.8, 1.9, 5, 12, 11_402_582_707_574_160_867),
            (.rack, 2.13, 3.2, 4, 10, 4_947_312_028_189_020_685),
        ]
        let bookRoles: [FurnitureItem.Role] = [.book0, .book1, .book2, .book3]
        for (kind, depth, height, levels, count, next) in cases {
            var rng = SplitMix64(seed: 17)
            let item = FurnitureItem.make(kind, width: 2.4, depth: depth, rng: &rng, clutter: 0.5)
            XCTAssertEqual(rng.nextUInt64(), next)
            XCTAssertEqual(item.size.y, height)
            let shelves = item.boxes.filter { $0.role == (kind == .rack ? .metal : .wood) && $0.hi.y - $0.lo.y < 0.04 }
            XCTAssertEqual(shelves.count, levels)
            let contents = item.boxes.filter { bookRoles.contains($0.role) || $0.role == .carton }
            XCTAssertEqual(contents.count, count)
            for box in contents {
                XCTAssertEqual(box.role == .carton, height > 2)
                XCTAssertTrue(shelves.contains { $0.hi.y == box.lo.y && $0.lo.x <= box.lo.x && box.hi.x <= $0.hi.x })
                XCTAssertLessThan(box.hi.y, height)
            }
        }
    }
}
