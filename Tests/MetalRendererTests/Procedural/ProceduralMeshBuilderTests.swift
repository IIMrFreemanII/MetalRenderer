import Foundation
import XCTest
@testable import EngineCore
@testable import Procedural

final class ProceduralMeshBuilderTests: XCTestCase {
    private let cooker = ProcCooker(environment: ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 }))

    func testOrderedBranchesAndEditsToAnEarlierPart() throws {
        let builder = ProcMeshBuilder()
        let box = try builder.node(.box, named: "block")
        let shifted = try box.then(.transform, named: "shifted", params: ["t": .vec3([2, 0, 0])])
        let doubled = try shifted.then(.transform, named: "doubled", params: ["scale": .float(2)])
        let left = try box.then(.transform, named: "left", params: ["t": .vec3([-3, 0, 0])])
        let assembly = try builder.node(.merge, named: "assembly", inputs: [left, doubled])
        let first = try builder.build(output: assembly)
        let output = try XCTUnwrap(first.outputNode)
        let leftID = try XCTUnwrap(first.named("left")?.id)
        let doubledID = try XCTUnwrap(first.named("doubled")?.id)
        XCTAssertEqual(first.inputs(of: output), [leftID, doubledID])
        XCTAssertEqual(Set(first.nodes.map(\.at)).count, first.nodes.count)
        let original = try cooker.cook(first, output).get()
        XCTAssertEqual(original.pointCount, 16)
        XCTAssertEqual(original.bounds.lo.x, -3.5, accuracy: 1e-5)
        XCTAssertEqual(original.bounds.hi.x, 5, accuracy: 1e-5)

        _ = try shifted.set("t", .vec3([5, 0, 0]))
        let revised = try builder.build(output: assembly)
        let updated = try cooker.cook(revised, output).get()
        XCTAssertEqual(updated.bounds.hi.x, 11, accuracy: 1e-5)
        XCTAssertEqual(updated.bounds.lo.x, original.bounds.lo.x)
        XCTAssertEqual(cooker.info[leftID]?.cached, true)
        XCTAssertEqual(cooker.info[doubledID]?.cached, false)
        XCTAssertEqual(cooker.info[output]?.cached, false)
        XCTAssertEqual(try cooker.cook(first, output).get().bounds.hi.x, original.bounds.hi.x)

        let preview = try builder.build(output: left)
        XCTAssertEqual(preview.displayNode, leftID)
        XCTAssertEqual(preview.outputNode, leftID)
        XCTAssertEqual(first.outputNode, output)
    }

    func testMergeBlockPreservesArrayInputOrderAndEmptyMerges() throws {
        let mesh = ProcMeshBuilder()
        let a = try mesh.node(.box, named: "a"), b = try mesh.node(.sphere, named: "b")
        let c = try mesh.node(.tube, named: "c")
        func inputs(_ part: ProcMeshBuilder.Part) throws -> [String?] {
            let graph = try mesh.build(output: part)
            return graph.inputs(of: try XCTUnwrap(graph.outputNode))
        }
        for include in [false, true] {
            let array = try mesh.merge(include ? [a, c, b, c, a] : [a, a, c, a], named: "array_\(include)")
            let block = try mesh.merge(named: "block_\(include)") {
                a
                if include { c }
                if include { b } else { a }
                for part in [c, a] { part }
            }
            XCTAssertEqual(try inputs(block), try inputs(array))
        }
        let empty = try mesh.merge(named: "empty") {}
        XCTAssertEqual(try inputs(empty), try inputs(mesh.merge([], named: "empty_array")))
    }

    func testFailedMergeRestoresEditsAndRetiresEscapedHandles() throws {
        let mesh = ProcMeshBuilder()
        let base = try mesh.node(.box, named: "base")
        let before = try mesh.build(output: base)
        var leakedPart: ProcMeshBuilder.Part?
        var leakedControl: ProcMeshBuilder.ScalarControl?
        func failedBranch() throws -> ProcMeshBuilder.Part {
            leakedControl = try mesh.scalar("width", default: 2)
            leakedPart = try mesh.merge(named: "nested") { base }
            try base.set("size", .vec3([4, 4, 4]))
            throw ProcGraph.EditError("abort")
        }
        XCTAssertThrowsError(try mesh.merge(named: "all") { try failedBranch() })
        XCTAssertEqual(try mesh.build(output: base), before)
        let part = try XCTUnwrap(leakedPart), control = try XCTUnwrap(leakedControl)
        XCTAssertThrowsError(try mesh.build(output: part))
        XCTAssertThrowsError(try control.set(1))

        // Even the same names at the same indices refer to new objects after rollback.
        let replacement = try mesh.box("nested", width: 1, height: 1, depth: 1)
        _ = try mesh.scalar("width", default: 3)
        let retry = try mesh.build(output: replacement)
        XCTAssertThrowsError(try part.set("size", .vec3([9, 9, 9])))
        XCTAssertThrowsError(try mesh.merge(named: "expired") { part })
        XCTAssertThrowsError(try mesh.box("child", width: part.height, height: 1, depth: 1))
        XCTAssertThrowsError(try control.set(9))
        XCTAssertThrowsError(try mesh.box("child", width: control, height: 1, depth: 1))
        XCTAssertEqual(try mesh.build(output: replacement), retry)

        let other = ProcMeshBuilder()
        let foreign = try other.node(.box, named: "foreign")
        XCTAssertThrowsError(try mesh.merge(named: "mixed") {
            try mesh.node(.sphere, named: "temporary")
            foreign
        })
        XCTAssertEqual(try mesh.build(output: replacement), retry)
    }

    func testSavedRecipeRecooksFromInstanceControls() throws {
        let builder = ProcMeshBuilder()
        try builder.control("width", value: .float(2), span: 1...8)
        let box = try builder.node(.box, named: "body")
            .expression("sizex", #"ch("../width")"#)
        let shifted = try box.then(.transform, named: "placed")
            .expression("tx", #"ch("../body/sizex") / 2"#)
        let graph = try builder.build(output: shifted)
        let asset = ProcAsset(name: "Body", graph: graph)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try ProcStore.write(asset, slug: "body", in: folder)
        let loaded = try XCTUnwrap(ProcStore.read("body", in: folder))
        XCTAssertEqual(asset, loaded)
        let output = try XCTUnwrap(loaded.graph.outputNode)
        let base = try cooker.cook(loaded.graph, output).get()
        XCTAssertEqual(base.bounds.lo.x, 0, accuracy: 1e-5)
        XCTAssertEqual(base.bounds.hi.x, 2, accuracy: 1e-5)
        let wider = loaded.graph.applying(loaded.values(["width": "6"]))
        let result = try cooker.cook(wider, output).get()
        XCTAssertEqual(result.bounds.lo.x, 0, accuracy: 1e-5)
        XCTAssertEqual(result.bounds.hi.x, 6, accuracy: 1e-5)
    }

    func testExplicitOutputAndReplacingAChannelRule() throws {
        let builder = ProcMeshBuilder()
        let box = try builder.node(.box, named: "body").expression("sizex", "4")
        let end = try box.then(.output, named: "result")
        XCTAssertThrowsError(try builder.build(output: box))
        let graph = try builder.build(output: end)
        let id = try XCTUnwrap(graph.named("result")?.id)
        XCTAssertEqual(graph.displayNode, id)
        XCTAssertEqual(graph.outputNode, id)
        XCTAssertEqual(try cooker.cook(graph, id).get().bounds.hi.x, 2, accuracy: 1e-5)
        _ = try box.set("size", .vec3([6, 1, 1]))
        let revised = try builder.build(output: end)
        XCTAssertEqual(try cooker.cook(revised, id).get().bounds.hi.x, 3, accuracy: 1e-5)
    }

    func testInvalidEditsLeaveRecipeIntact() throws {
        let builder = ProcMeshBuilder(), other = ProcMeshBuilder()
        let box = try builder.node(.box, named: "body")
        let outsider = try other.node(.box, named: "body")
        try builder.control("width", value: .float(1))
        let before = try builder.build(output: box)

        XCTAssertThrowsError(try builder.node(.sphere, named: "body"))
        XCTAssertThrowsError(try builder.node(.transform, named: "move", inputs: [box, box]))
        XCTAssertThrowsError(try builder.node(.merge, named: "merge", inputs: [box, outsider]))
        XCTAssertThrowsError(try builder.build(output: outsider))
        XCTAssertThrowsError(try builder.node(.box, named: "typo", params: ["szie": .vec3([1, 1, 1])]))
        XCTAssertThrowsError(try box.set("size", .string("big")))
        XCTAssertThrowsError(try box.expression("sizeq", "1"))
        XCTAssertThrowsError(try builder.control("width", value: .float(2)))
        XCTAssertEqual(try builder.build(output: box), before)
    }
}
