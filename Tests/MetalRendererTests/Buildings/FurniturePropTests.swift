import XCTest
@testable import Buildings
import EngineCore

final class FurniturePropTests: XCTestCase {
    // Ordered material roles and subsequent random draws from the original recipes at seed 17.
    func testSeededClutter() {
        let cases: [(FurnitureItem.Kind, Float, [FurnitureItem.Role], [FurnitureItem.Role], UInt64)] = [
            (.nightstand, 0.5, [.wood, .woodDark], [.ceramic, .shade], 7_220_676_901_988_789_713),
            (.nightstand, 1, [.wood, .woodDark, .book1], [.ceramic, .shade], 6_056_616_057_409_641_356),
            (.desk, 0.5, [.wood, .woodDark, .woodDark, .screen, .dark, .dark, .paper], [], 6_056_616_057_409_641_356),
            (.coatRack, 0.5, [.woodDark, .chrome, .chrome, .fabric, .chrome, .fabric], [], 4_130_155_771_025_092_611),
        ]
        for (kind, clutter, boxes, cylinders, next) in cases {
            var rng = SplitMix64(seed: 17)
            let item = FurnitureItem.make(kind, width: 0.85, depth: 0.8, rng: &rng, clutter: clutter)
            XCTAssertEqual(item.boxes.map(\.role), boxes, kind.rawValue)
            XCTAssertEqual(item.cylinders.map(\.role), cylinders, kind.rawValue)
            XCTAssertEqual(rng.nextUInt64(), next, kind.rawValue)
        }
    }

    func testOneTwoAndThreeCartonStacks() throws {
        let cases: [(seed: UInt64, count: Int, height: Float, next: UInt64)] = [
            (17, 1, 0.3426294, 6_056_616_057_409_641_356),
            (0, 2, 0.63327384, 17_909_611_376_780_542_444),
            (1, 3, 1.185783, 8_195_237_237_126_968_761),
        ]
        for sample in cases {
            var rng = SplitMix64(seed: sample.seed)
            let stack = FurnitureItem.make(.boxes, width: 0.85, depth: 0.8, rng: &rng, clutter: 0.5)
            XCTAssertEqual(stack.boxes.count, sample.count)
            XCTAssertEqual(stack.size.y, sample.height)
            XCTAssertEqual(rng.nextUInt64(), sample.next)
            XCTAssertTrue(stack.pushable)
            XCTAssertEqual(stack.mass, 6)
            var y: Float = 0
            for carton in stack.boxes {
                XCTAssertEqual(carton.role, .carton)
                XCTAssertEqual(carton.lo.y, y)
                y = carton.hi.y
            }
            XCTAssertEqual(y, sample.height)
            XCTAssertEqual(stack.collisionBoxes.count, 1)
            let bounds = try XCTUnwrap(stack.collisionBoxes.first)
            XCTAssertEqual(bounds.lo.y, 0)
            XCTAssertEqual(bounds.hi.y, sample.height)
        }
    }

    func testWallDecorAndRugHaveNoColliders() {
        for kind: FurnitureItem.Kind in [.frame, .coatRack, .rug] {
            var rng = SplitMix64(seed: 17)
            let item = FurnitureItem.make(kind, width: 0.85, depth: 0.8, rng: &rng, clutter: 1)
            XCTAssertTrue(item.collisionBoxes.isEmpty, kind.rawValue)
        }
    }
}
