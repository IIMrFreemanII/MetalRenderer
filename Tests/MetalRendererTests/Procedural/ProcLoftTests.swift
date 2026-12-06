import Foundation
import XCTest
import simd
@testable import Procedural

final class ProcLoftTests: XCTestCase {
    private let lower: [SIMD3<Float>] = [[-1, 0, 1], [1, 0, 1], [1, 0, -1], [-1, 0, -1]]
    private let upper: [SIMD3<Float>] = [[-0.5, 2, 0.8], [1.5, 2, 0.8], [1.5, 2, -0.4], [-0.5, 2, -0.4]]

    private func cook(_ graph: ProcGraph) throws -> ProcGeo {
        let cooker = ProcCooker(environment: ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 }))
        return try cooker.cook(graph, XCTUnwrap(graph.outputNode)).get()
    }

    func testClosedLoftRoundTripsWithSharedPointsAndOutwardFaces() throws {
        let b = ProcMeshBuilder()
        let loft = try b.loft("housing", sections: [lower, upper])
        let graph = try b.build(output: loft)
        let saved = try JSONDecoder().decode(ProcGraph.self, from: JSONEncoder().encode(graph))
        let geo = try cook(saved)
        XCTAssertEqual(geo, try cook(graph))
        XCTAssertEqual(geo.P, lower + upper)
        XCTAssertEqual(geo.primCount, 6)
        XCTAssertEqual(geo.primNormal(4), [0, -1, 0])
        XCTAssertEqual(geo.primNormal(5), [0, 1, 0])
        var edges: [SIMD2<Int32>: Int] = [:]
        for face in 0..<geo.primCount {
            let ids = Array(geo.primPoints(face))
            for i in ids.indices { edges[SIMD2(ids[i], ids[(i + 1) % ids.count]), default: 0] += 1 }
            let center = geo.primCenter(face)
            XCTAssertGreaterThan(dot(center - [0.25, 1, 0.1], geo.primNormal(face)), 0)
        }
        for (edge, count) in edges {
            XCTAssertEqual(count, 1)
            XCTAssertEqual(edges[SIMD2(edge.y, edge.x)], 1)
        }
    }

    func testOpenEndsAndAChangingMiddleSection() throws {
        let b = ProcMeshBuilder()
        let middle = lower.map { $0 * [1.5, 1, 0.4] + [0.2, 1, 0.1] }
        let part = try b.loft("sleeve", sections: [lower, middle, upper], capped: false)
        let geo = try cook(b.build(output: part))
        XCTAssertEqual(geo.P, lower + middle + upper)
        XCTAssertEqual(geo.primCount, 8)
        XCTAssertEqual(Array(geo.primPoints(3)), [3, 0, 4, 7])
        XCTAssertEqual(Array(geo.primPoints(4)), [4, 5, 9, 8])
    }

    func testStripCapsPairTheTwoSkinsAcrossACurvedReturn() throws {
        let outer: [SIMD3<Float>] = [[-1, 0, 0], [0, 0, 1], [1, 0, 0]]
        let inner = outer.map { $0 - [0, 0, 0.1] }
        let shape = outer + inner.reversed()
        let builder = ProcMeshBuilder()
        let strip = try builder.loft("visor", sections: [shape, shape.map { $0 + [0, 1, 0] }], caps: .strip)
        let mesh = try cook(builder.build(output: strip))
        XCTAssertEqual(mesh.primCount, 10)
        XCTAssertEqual(Array(mesh.primPoints(6)), [5, 4, 1, 0])
        XCTAssertEqual(Array(mesh.primPoints(7)), [6, 7, 10, 11])
        XCTAssertEqual(Array(mesh.primPoints(8)), [4, 3, 2, 1])
        XCTAssertEqual(Array(mesh.primPoints(9)), [7, 8, 9, 10])
        XCTAssertThrowsError(try builder.loft("unpaired", sections: [outer, outer.map { $0 + [0, 1, 0] }], caps: .strip))
    }

    func testMalformedSectionsFailAtConstructionAndWhenEdited() throws {
        let b = ProcMeshBuilder()
        XCTAssertThrowsError(try b.loft("empty", sections: []))
        XCTAssertThrowsError(try b.loft("incomplete", sections: [lower]))
        XCTAssertThrowsError(try b.loft("mismatch", sections: [lower, Array(upper.dropLast())]))
        XCTAssertThrowsError(try b.loft("repeated", sections: [lower + [lower[0]], upper + [upper[0]]]))
        XCTAssertThrowsError(try b.loft("same", sections: [lower, lower]))
        XCTAssertThrowsError(try b.loft("reversed", sections: [lower, upper.reversed()]))
        var bad = upper
        bad[1].z = .nan
        XCTAssertThrowsError(try b.loft("infinite", sections: [lower, bad]))
        let raw = try b.node(.loft, named: "edited", params: ["columns": .int(Int.max), "points": .points(lower + upper)])
        XCTAssertThrowsError(try cook(b.build(output: raw)))
    }
}
