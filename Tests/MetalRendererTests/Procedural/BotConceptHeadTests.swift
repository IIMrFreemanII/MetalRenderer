import EngineCore
import Foundation
import Procedural
import XCTest
import simd

final class BotConceptHeadTests: XCTestCase {
    private struct Design: Decodable {
        struct Part: Decodable {
            let group, id, side, bone, material: String
            let center, size: SIMD3<Float>
        }
        let parts: [Part]
    }

    private func cook(_ values: [String: ProcParam]) throws -> ProcGeo {
        let asset = try XCTUnwrap(ProcStore.read("botconcept-blockout", in: Assets.directory.appendingPathComponent("Procedural")))
        let graph = asset.graph.applying(values)
        return try ProcCooker(environment: .assets).cook(graph, try XCTUnwrap(graph.outputNode)).get()
    }

    private func rows(_ mesh: ProcGeo, _ attr: String) throws -> [String] {
        guard case let .string(rows, values) = mesh.prims[attr] else { throw ProcCookError("Missing primitive " + attr) }
        return rows.map { values[Int($0)] }
    }

    private func verticesByPart(_ mesh: ProcGeo) throws -> [String: Set<SIMD3<Float>>] {
        var sets: [String: Set<SIMD3<Float>>] = [:]
        for (i, id) in try rows(mesh, "part").enumerated() {
            for point in mesh.primPoints(i) { sets[id, default: []].insert(mesh.P[Int(point)]) }
        }
        return sets
    }

    func testIsolatedAssetHasEveryBlueprintFittingAndItsInstalledGeometry() throws {
        let partsFile = Assets.directory.appendingPathComponent("Characters/BotConcept/bot-dimensions.json")
        let parts = try JSONDecoder().decode(Design.self, from: Data(contentsOf: partsFile)).parts.filter { $0.group == "Head" }
        let mesh = try cook(["headOnly": .bool(true)])
        let ids = try rows(mesh, "part"), mats = try rows(mesh, "material"), bones = try rows(mesh, "bone")
        var expected: [String: Design.Part] = [:]
        for p in parts {
            for id in p.side == "pair" ? ["left_" + p.id, "right_" + p.id] : [p.id] { expected[id] = p }
        }
        XCTAssertEqual(Set(ids), Set(expected.keys))
        for i in ids.indices where mats[i] != expected[ids[i]]?.material || bones[i] != expected[ids[i]]?.bone {
            XCTFail("Wrong finish or attachment on " + ids[i])
            break
        }
        let head = try verticesByPart(mesh), whole = try verticesByPart(cook([:]))
        for (id, points) in head {
            XCTAssertEqual(points, whole[id], id + " differs between inspection and installed views")
        }
        XCTAssertEqual(try XCTUnwrap(head["crown_shell"]?.map(\.y).max()), 1.8, accuracy: 0.001)
        let chestTop = try XCTUnwrap(whole["breastplate"]?.map(\.y).max())
        let frontSkirt = try XCTUnwrap(head["neck_collar"]?.filter { $0.z > 0.03 }.map(\.y).min())
        XCTAssertEqual(frontSkirt - chestTop, 0.002, accuracy: 0.0001)

        // A circumference or a bearing axis distorted by the exterior fit will show up here.
        let dimensioned: Set<String> = ["temple_bezel", "temple_disc", "temple_shaft", "sensor_bar",
                                        "sensor_lens_inner", "sensor_lens_outer", "neck_post", "skull_ball"]
        for (instance, part) in expected where dimensioned.contains(part.id) {
            let points = try XCTUnwrap(head[instance])
            let first = try XCTUnwrap(points.first)
            let lo = points.reduce(first, simd_min) * 1000, hi = points.reduce(first, simd_max) * 1000
            var center = part.center
            if instance.hasPrefix("right_") { center.x = -center.x }
            XCTAssertLessThan(simd_length((hi + lo) / 2 - center), 0.15, instance + " center, mm")
            XCTAssertLessThan(simd_length((hi - lo) - part.size), 0.18, instance + " size, mm")
        }
    }

    func testHeadAndNeckKeepTheirPivotsAndExplodedFittingsTravelOnBothSides() throws {
        let mesh = try cook(["headOnly": .bool(true)]), rest = try verticesByPart(mesh)
        let posed = try cook(["headOnly": .bool(true), "headTurn": .float(35), "neckTilt": .float(-12)])
        let headPivot = try XCTUnwrap(mesh.detail.vectors3("joint_Head")?.first)
        let neckPivot = try XCTUnwrap(mesh.detail.vectors3("joint_Neck")?.first)
        let yaw = simd_quatf(angle: 35 * .pi/180, axis: [0,1,0]), tilt = simd_quatf(angle: -12 * .pi/180, axis: [1,0,0])
        let bones = try rows(mesh, "bone")
        XCTAssertEqual(mesh.vertexPoint, posed.vertexPoint)
        var worst: Float = 0
        for p in bones.indices {
            for v in mesh.primPoints(p) {
                let i = Int(v), q = mesh.P[i]
                let at = bones[p] == "Head" ? headPivot + yaw.act(q - headPivot) : q
                worst = max(worst, simd_distance(neckPivot + tilt.act(at - neckPivot), posed.P[i]))
            }
        }
        XCTAssertLessThan(worst, 0.000004)
        let separated = try verticesByPart(cook(["headOnly": .bool(true), "headExplode": .float(1)]))
        func boundsCenter(_ cloud: Set<SIMD3<Float>>?) throws -> SIMD3<Float> {
            let points = try XCTUnwrap(cloud), seed = try XCTUnwrap(points.first)
            return (points.reduce(seed, simd_min) + points.reduce(seed, simd_max)) / 2
        }
        for (id, delta): (String, SIMD3<Float>) in [
            ("left_temple_disc", [0.11,0,0]), ("right_temple_disc", [-0.11,0,0]),
            ("visor_lens", [0,0,0.25]), ("sensor_bar", [0,0,0.105]), ("crown_shell", [0,0.095,0]),
            ("cranial_frame", .zero)] {
            let travel = try boundsCenter(separated[id]) - boundsCenter(rest[id])
            XCTAssertLessThan(simd_length(travel - delta), 0.00001, id)
        }
    }

    func testVisibleLightAndBrowFollowTheRegisteredElevations() throws {
        let head = try verticesByPart(cook(["headOnly": .bool(true)]))
        let light = try XCTUnwrap(head["visor_light"])
        let center = light.filter { abs($0.x) < 0.003 }
        let centerY = (try XCTUnwrap(center.map(\.y).min()) + XCTUnwrap(center.map(\.y).max())) / 2
        // Center of the white stripe in the registered front and side drawings, in metres.
        XCTAssertEqual(centerY, 1.656, accuracy: 0.004)
        for sign: Float in [-1, 1] {
            let tip = try XCTUnwrap(light.max { sign * $0.x < sign * $1.x })
            XCTAssertGreaterThan(tip.y - centerY, 0.004)
            XCTAssertLessThan(tip.z, try XCTUnwrap(center.map(\.z).max()) - 0.030)
        }
        let crown = try XCTUnwrap(head["crown_shell"])
        let brow = try XCTUnwrap(crown.filter { abs($0.x) < 0.003 && $0.z > 0.10 }.map(\.y).min())
        XCTAssertEqual(brow, 1.662, accuracy: 0.006)
    }
}
