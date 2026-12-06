import XCTest
@testable import Buildings
import EngineCore

final class FurnitureLayoutTests: XCTestCase {
    private func make(_ kind: FurnitureItem.Kind, _ width: Float, _ depth: Float) -> FurnitureItem {
        var rng = SplitMix64(seed: 17)
        return FurnitureItem.make(kind, width: width, depth: depth, rng: &rng, clutter: 1)
    }

    func testBedPillowsFollowMattressWidth() throws {
        for kind: FurnitureItem.Kind in [.bed, .single] {
            for width: Float in [0.95, 1.8] {
                let bed = make(kind, width, 2)
                let mattress = try XCTUnwrap(bed.boxes.first { $0.role == .linen })
                XCTAssertEqual(mattress.hi.x, width - 0.03)
                let pillows = bed.boxes.filter { $0.role == .linen && $0.lo.y == mattress.hi.y }
                XCTAssertEqual(pillows.count, kind == .bed ? 2 : 1)
                let first = try XCTUnwrap(pillows.first), last = try XCTUnwrap(pillows.last)
                XCTAssertEqual(first.lo.x, 0.08)
                XCTAssertEqual(width - last.hi.x, 0.14, accuracy: 1e-6)
                if kind == .bed {
                    XCTAssertEqual(last.lo.x - first.hi.x, 0.06, accuracy: 1e-6)
                    XCTAssertEqual(first.hi.x - first.lo.x, last.hi.x - last.lo.x, accuracy: 1e-6)
                }
                let bounds = bed.collisionBoxes
                XCTAssertEqual(bounds.map { $0.lo }, [.zero, .zero])
                XCTAssertEqual(bounds.map { $0.hi }, [[width, 0.58, 2], [width, 1, 0.05]])
            }
        }
    }

    func testDeskClusterScreensFollowTheirWorkstations() throws {
        for (width, depth): (Float, Float) in [(2, 1.5), (3.2, 2.25)] {
            let desks = make(.deskCluster, width, depth)
            let tops = desks.boxes.filter { $0.role == .wood }
            let screens = desks.boxes.filter { $0.role == .screen }
            XCTAssertEqual(tops.count, 4)
            XCTAssertEqual(screens.count, 4)
            for (index, pair) in zip(tops, screens).enumerated() {
                let (top, screen) = pair
                let centerX = width * (index.isMultiple(of: 2) ? 0.25 : 0.75)
                XCTAssertEqual((screen.lo.x + screen.hi.x) / 2, centerX, accuracy: 1e-6)
                XCTAssertEqual((top.lo.x + top.hi.x) / 2, centerX, accuracy: 1e-6)
                XCTAssertEqual(top.hi.x - top.lo.x, width / 2 - 0.02, accuracy: 1e-6)
                XCTAssertEqual(top.hi.z - top.lo.z, depth / 2 - 0.02, accuracy: 1e-6)
                XCTAssertEqual(screen.lo.z, depth / 2 + (index < 2 ? -0.1 : 0.06), accuracy: 1e-6)
            }
            let divider = try XCTUnwrap(desks.boxes.first { $0.role == .glass })
            XCTAssertEqual((divider.lo.z + divider.hi.z) / 2, depth / 2, accuracy: 1e-6)
            XCTAssertEqual(desks.collisionBoxes.map { $0.lo }, [.zero])
            XCTAssertEqual(desks.collisionBoxes.map { $0.hi }, [[width, 0.76, depth]])
        }
    }

    func testKitchenSeamsSinkFaucetAndHobFollowWidth() throws {
        let fixtures: [(width: Float, seams: [Float], sinkWidth: Float, hob: Bool)] = [
            (0.9, [], 0.27, false), (1.6, [0.8], 0.48, false),
            (Float(1.6).nextUp, [0.8], 0.48, true), (3, [0.6, 1.2, 1.8, 2.4], 0.8, true),
        ]
        for (width, centers, sinkWidth, hasHob) in fixtures {
            let kitchen = make(.kitchen, width, 0.6)
            let seams = kitchen.boxes.filter { $0.role == .woodDark }
            XCTAssertEqual(seams.count, centers.count)
            for (seam, center) in zip(seams, centers) {
                XCTAssertEqual((seam.lo.x + seam.hi.x) / 2, center, accuracy: 1e-6)
            }
            let sink = try XCTUnwrap(kitchen.boxes.first { $0.role == .chrome })
            XCTAssertEqual(sink.lo.x, width / 4)
            XCTAssertEqual(sink.hi.x - sink.lo.x, sinkWidth, accuracy: 1e-6)
            let faucet = try XCTUnwrap(kitchen.cylinders.first { $0.role == .chrome })
            XCTAssertEqual(faucet.base.x, (sink.lo.x + sink.hi.x) / 2, accuracy: 1e-6)
            XCTAssertEqual(faucet.segments, 6)
            let hobs = kitchen.boxes.filter { $0.role == .dark }
            XCTAssertEqual(hobs.count, hasHob ? 1 : 0)
            if let hob = hobs.first { XCTAssertEqual(width - hob.hi.x, 0.15, accuracy: 1e-6) }
            XCTAssertEqual(kitchen.collisionBoxes.map { $0.lo }, [.zero, [0, 1.45, 0]])
            XCTAssertEqual(kitchen.collisionBoxes.map { $0.hi }, [[width, 0.9, 0.6], [width, 2.15, 0.34]])
        }
    }
}
