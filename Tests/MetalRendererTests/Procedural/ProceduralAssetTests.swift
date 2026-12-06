import XCTest
import simd
@testable import EngineCore
@testable import MetalRenderer
@testable import Modeling
@testable import Procedural

/// Procedural assets: references and their values, cooking into a scene's mesh, the cooked-mesh cache, instances
/// placed by points. PROCEDURAL_DEMO=1 also writes the demo assets (Assets/Procedural) and the Procedural scene's file.
final class ProceduralAssetTests: XCTestCase {
    private let none = ProcEnvironment(file: { _ in nil }, stamp: { _ in 0 })

    func testReferences() {
        let r = ProcAssetReference("fence?height=2.5&color=1,0.5,0&name=a%20b")
        XCTAssertEqual(r.slug, "fence")
        XCTAssertEqual(r.values["height"], "2.5")
        XCTAssertEqual(r.values["name"], "a b")
        XCTAssertEqual(ProcAssetReference(String(r.asset.dropFirst(5))), r)
        XCTAssertEqual(ProcAssetReference(slug: "rock").asset, "proc:rock")
    }

    /// A box whose height and seed are promoted.
    private func boxAsset() -> ProcAsset {
        var g = ProcGraph()
        let box = g.add(.box)
        let noise = g.add(.attribnoise, params: ["amp": .float(0)])
        g.link(box, to: noise)
        g.setDisplay(noise)
        g.interface = [PromotedParam("height", value: .vec3([1, 1, 1]), targets: [.init(node: "box1", param: "size")]),
                       PromotedParam("seed", value: .int(0), targets: [.init(node: "attribnoise1", param: "seed")])]
        return ProcAsset(name: "Box", graph: g, materials: [MaterialSlot(name: "Material", baseColor: [1, 0, 0, 1])])
    }

    /// `proc:<slug>?frame=<n>`: the frame its expressions read; each frame's cook is a mesh of its own, copies share it.
    func testPlacedFrame() throws {
        var g = ProcGraph()
        let box = g.add(.box)
        g.nodes[g.index(of: box)!].expressions["sizex"] = "$F"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proc-frame-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("METALRENDERER_PROCEDURAL", folder.path, 1)
        defer { unsetenv("METALRENDERER_PROCEDURAL"); try? FileManager.default.removeItem(at: folder) }
        try ProcStore.write(ProcAsset(name: "Bar", graph: g), slug: "bar")
        let scene = Scene()
        let instances = scene.instances.count
        for f in ["1", "3", "3"] { scene.addProcAsset("bar?frame=\(f)", transform: matrix_identity_float4x4) }
        XCTAssertEqual(scene.proceduralMeshes.count, 2)
        XCTAssertEqual(scene.instances.count - instances, 3)
        let widths = scene.proceduralMeshes.values.map { scene.meshBounds[$0.mesh] }.map { $0.1.x - $0.0.x }.sorted()
        XCTAssertEqual(widths[0], 1, accuracy: 1e-5)
        XCTAssertEqual(widths[1], 3, accuracy: 1e-5)
        // Pinned by frame=: none plays.
        XCTAssertTrue(scene.procFlipbooks.isEmpty)
    }

    /// A temporary library with `assets` in it, for the test's length.
    private func library(_ assets: [String: ProcAsset]) throws -> () -> Void {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proc-play-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("METALRENDERER_PROCEDURAL", folder.path, 1)
        for (slug, a) in assets { try ProcStore.write(a, slug: slug) }
        return { unsetenv("METALRENDERER_PROCEDURAL"); try? FileManager.default.removeItem(at: folder) }
    }

    /// A placed asset whose frames cook differently plays them: a mesh per distinct frame (frames that hold share one),
    /// its instance given each frame's by the scene's clock, round again; one that doesn't read the frame stays one mesh.
    func testPlacedAssetsPlay() throws {
        var g = ProcGraph()
        let box = g.add(.box)
        g.nodes[g.index(of: box)!].curves["sizex"] = ProcCurve([ProcKey(frame: 1, value: 1, interpolation: .linear), ProcKey(frame: 5, value: 5)])
        g.frames = 1...8
        var still = ProcGraph()
        still.add(.box)
        let done = try library(["grow": ProcAsset(name: "Grow", graph: g), "still": ProcAsset(name: "Still", graph: still)])
        defer { done() }
        let scene = Scene()
        let meshes = scene.proceduralMeshes.count
        scene.addProcAsset("still", transform: matrix_identity_float4x4)
        XCTAssertTrue(scene.procFlipbooks.isEmpty)
        scene.addProcAsset("grow", transform: matrix_identity_float4x4)
        XCTAssertEqual(scene.proceduralMeshes.count - meshes, 1 + 5)    // frames 5 to 8 hold: one mesh
        let book = try XCTUnwrap(scene.procFlipbooks.first)
        XCTAssertEqual(book.frames.count, 8)
        XCTAssertTrue(scene.instances[book.instance].moves)
        XCTAssertFalse(scene.instances[book.instance].isStatic)
        func width() -> Float { let b = scene.meshBounds[scene.instances[book.instance].mesh]; return b.1.x - b.0.x }
        XCTAssertEqual(width(), 1, accuracy: 1e-5)
        XCTAssertTrue(scene.showProcFrames(at: 2.5 / 24))               // frame 3
        XCTAssertEqual(width(), 3, accuracy: 1e-5)
        _ = scene.showProcFrames(at: 5.5 / 24)
        let six = scene.instances[book.instance].mesh
        XCTAssertFalse(scene.showProcFrames(at: 7.5 / 24))              // frame 8: frame 6's mesh, nothing changed
        XCTAssertEqual(scene.instances[book.instance].mesh, six)
        XCTAssertEqual(width(), 5, accuracy: 1e-5)
        _ = scene.showProcFrames(at: 8.5 / 24)                          // round again: frame 1
        XCTAssertEqual(width(), 1, accuracy: 1e-5)
        // frames= plays those frames only.
        scene.addProcAsset("grow?frames=2-3", transform: matrix_identity_float4x4)
        XCTAssertEqual(scene.procFlipbooks.count, 2)
        XCTAssertEqual(scene.procFlipbooks[1].frames.count, 2)
    }

    /// The assets an asset's points place follow its frames.
    func testPlacedChildrenFollowFrames() throws {
        var parent = ProcGraph()
        let line = parent.add(.line, params: ["points": .int(2), "dir": .vec3([1, 0, 0]), "dist": .float(2)])
        let tag = parent.add(.attribcreate, params: ["name": .string("instance"), "type": .string("string"), "string": .string("proc:cube")])
        parent.link(line, to: tag)
        parent.setDisplay(tag)
        parent.nodes[parent.index(of: line)!].curves["dist"] = ProcCurve([ProcKey(frame: 1, value: 2, interpolation: .linear), ProcKey(frame: 3, value: 6)])
        parent.frames = 1...3
        var cube = ProcGraph()
        cube.add(.box)
        let done = try library(["row": ProcAsset(name: "Row", graph: parent), "cube": ProcAsset(name: "Cube", graph: cube)])
        defer { done() }
        let scene = Scene()
        let first = scene.instances.count
        scene.addProcAsset("row", transform: translate([0, 10, 0]))
        // The line has no triangles: only the two cubes, which move.
        XCTAssertEqual(scene.instances.count - first, 2)
        let far = scene.instances[first + 1]
        let move = try XCTUnwrap(far.animation)
        XCTAssertEqual(far.transform.columns.3.x, 2, accuracy: 1e-5)
        XCTAssertEqual(move(0).columns.3.x, 2, accuracy: 1e-5)
        XCTAssertEqual(move(2.5 / 24).columns.3.x, 6, accuracy: 1e-5)
        XCTAssertEqual(move(2.5 / 24).columns.3.y, 10, accuracy: 1e-5)
        XCTAssertEqual(scene.instances[first].animation?(2.5 / 24).columns.3.x ?? .nan, 0, accuracy: 1e-5)
    }

    func testCookWithValues() throws {
        let a = boxAsset()
        let values = a.values(["height": "1,3,1", "seed": "4", "unknown": "1"])
        XCTAssertEqual(values["height"], .vec3([1, 3, 1]))
        XCTAssertEqual(values["seed"], .int(4))
        XCTAssertNil(values["unknown"])
        let c = try a.cook(values, environment: none).get()
        XCTAssertEqual(c.rendered.triangleCount, 12)
        XCTAssertEqual(c.rendered.positions.map(\.y).max() ?? 0, 1.5, accuracy: 1e-5)
        XCTAssertEqual(c.rendered.materials.first?.baseColor, [1, 0, 0, 1])
        // Cached: the second time from the file, the same mesh; other values another file.
        let first = try a.cached(values, environment: none).get()
        let again = try a.cached(values, environment: none).get()
        XCTAssertEqual(first.rendered.positions, again.rendered.positions)
        XCTAssertNotEqual(a.cacheName(values, environment: none), a.cacheName([:], environment: none))
        XCTAssertEqual(a.cacheName(values, environment: none), a.cacheName(values, environment: none))
    }

    func testInstancesFromPoints() throws {
        var g = ProcGraph()
        let line = g.add(.line, params: ["points": .int(3), "dir": .vec3([1, 0, 0]), "dist": .float(4)])
        let tag = g.add(.attribcreate, params: ["name": .string("instance"), "type": .string("string"), "string": .string("mesh:rock")])
        let ps = g.add(.attribcreate, params: ["name": .string("pscale"), "value": .vec4([2, 0, 0, 0])])
        g.link(line, to: tag); g.link(tag, to: ps)
        g.setDisplay(ps)
        let c = try ProcAsset(name: "Row", graph: g).cook([:], environment: none).get()
        XCTAssertEqual(c.instances.count, 3)
        XCTAssertEqual(c.instances[2].asset, "mesh:rock")
        XCTAssertEqual(c.instances[2].transform.columns.3.x, 4, accuracy: 1e-5)
        XCTAssertEqual(c.instances[0].transform.columns.0.x, 2, accuracy: 1e-5)
        // Through the cache too.
        let cached = try ProcAsset(name: "Row", graph: g).cached([:], environment: none).get()
        XCTAssertEqual(cached.instances.map(\.asset), c.instances.map(\.asset))
    }

    func testStore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proc-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try ProcStore.write(boxAsset(), slug: "box", in: folder)
        XCTAssertEqual(ProcStore.list(in: folder), ["box"])
        XCTAssertEqual(ProcStore.read("box", in: folder), boxAsset())
    }

    func testSavedFenceUpdatesPostsAndBothRails() throws {
        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        let saved = try XCTUnwrap(ProcStore.read("fence", in: folder))
        XCTAssertEqual(saved, try ProceduralDemo.fence())
        let cooker = ProcCooker(environment: none)
        func cook(_ name: String, in graph: ProcGraph) throws -> ProcGeo {
            let node = try XCTUnwrap(graph.named(name))
            return try cooker.cook(graph, node.id).get()
        }

        let rails = try cook("rails", in: saved.graph)
        let postFaces = 6
        XCTAssertEqual(try cook("post", in: saved.graph).primCount, postFaces)
        var postCounts: [Int] = []
        for spacing: Float in [0.3, 1.5, 5] {
            let graph = saved.graph.applying(["spacing": .float(spacing)])
            let posts = try cook("posts", in: graph)
            postCounts.append(posts.primCount / postFaces)
            XCTAssertEqual(try cook("rails", in: graph), rails)
            let output = try cooker.cook(graph, XCTUnwrap(graph.outputNode)).get()
            XCTAssertEqual(output.primCount, posts.primCount + rails.primCount)
        }
        XCTAssertGreaterThan(postCounts[0], postCounts[1])
        XCTAssertGreaterThan(postCounts[1], postCounts[2])

        // Straighten and move the saved path. Both rail centerlines and all five posts must move with it.
        var edited = saved.graph
        let path = try XCTUnwrap(edited.named("path"))
        edited.setParam(path.id, "points", .points([[0, 0, 2], [6, 0, 2]]))
        let movedPosts = try cook("posts", in: edited)
        XCTAssertEqual(movedPosts.primCount, 5 * postFaces)
        XCTAssertEqual(movedPosts.bounds.lo.z, 2 - 0.06, accuracy: 1e-4)
        XCTAssertEqual(movedPosts.bounds.hi.z, 2 + 0.06, accuracy: 1e-4)
        let movedRails = try cook("rails", in: edited)
        for height: Float in [0.5, 0.95] {
            let points = movedRails.P.filter { abs($0.y - height) < 0.04 }
            XCTAssertEqual(try XCTUnwrap(points.map(\.x).min()), 0, accuracy: 1e-4)
            XCTAssertEqual(try XCTUnwrap(points.map(\.x).max()), 6, accuracy: 1e-4)
            XCTAssertEqual(try XCTUnwrap(points.map(\.z).min()), 2 - 0.035, accuracy: 1e-4)
            XCTAssertEqual(try XCTUnwrap(points.map(\.z).max()), 2 + 0.035, accuracy: 1e-4)
        }
    }

    // MARK: The demo

    /// Select the fence, the rock pair, or the full demo with PROCEDURAL_DEMO=fence, rocks, or 1.
    func testWriteDemo() throws {
        let selection = ProcessInfo.processInfo.environment["PROCEDURAL_DEMO"]
        let folder = SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")
        if selection == "fence" {
            try ProcStore.write(ProceduralDemo.fence(), slug: "fence", in: folder)
            return
        }
        if selection == "rocks" {
            for (slug, asset) in try ProceduralDemo.rocks() {
                try ProcStore.write(asset, slug: slug, in: folder)
            }
            return
        }
        guard selection == "1" else { throw XCTSkip("Set PROCEDURAL_DEMO to fence, rocks, or 1 to regenerate demo assets") }
        for (slug, asset) in try ProceduralDemo.assets() {
            try ProcStore.write(asset, slug: slug, in: folder)
            // Each cooks.
            let c = try asset.cook([:], environment: .assets).get()
            XCTAssertGreaterThan(c.rendered.triangleCount + c.instances.count, 0, slug)
            let badNormals = c.rendered.normals.filter { !($0.x.isFinite && $0.y.isFinite && $0.z.isFinite) || simd_length($0) < 0.5 }.count
            XCTAssertEqual(badNormals, 0, "\(slug): normals that aren't unit")
        }
        try ProceduralDemo.sceneFile().write(to: SceneFile.url(for: SceneKind("procedural")))
    }
}

/// The demo's assets, made as a user would in the Procedural workspace.
enum ProceduralDemo {
    static func fence() throws -> ProcAsset {
        let mesh = ProcMeshBuilder()
        let spacing = try mesh.scalar("spacing", default: 1.5, span: 0.3...5)
        let path = try mesh.smoothPath("path", points: [[-6, 0, 0], [-2, 0, -1.5], [2, 0, -1], [6, 0, 1]])
        let placements = try path.resampled(spacing: spacing, named: "spacing")
        let post = try mesh.box("post", width: 0.12, height: 1.2, depth: 0.12, center: .init(0, 0.6, 0))
        let posts = try post.copied(to: placements, named: "posts")

        // Both rails follow the original path continuously as the posts are redistributed.
        let railPaths = try mesh.merge(named: "merge1") {
            for (index, height) in [0.95, 0.5].enumerated() {
                try path.offset(by: .init(0, height, 0), named: "transform\(index + 1)")
            }
        }
        let rails = try railPaths.sweptSquare(width: 0.07, named: "rails")
        let fence = try mesh.merge(named: "fence") {
            posts
            rails
        }
        let painted = try fence.material("wood", named: "attribcreate1")
        let wood = MaterialSlot(name: "wood", baseColor: [0.42, 0.27, 0.15, 1], roughness: 0.7)
        return try ProcAsset(name: "Fence", graph: mesh.build(output: painted), materials: [wood])
    }

    static func rocks() throws -> [(String, ProcAsset)] {
        try [("rock", .rock()), ("rock-field", .rockField())]
    }

    static func assets() throws -> [(String, ProcAsset)] {
        var out = try rocks()
        out.append(("fence", try fence()))

        // A bush: an L-system's branches as wires, thinner each level.
        var bush = ProcGraph()
        let ls = bush.add(.lsystem, params: ["generations": .int(3), "angle": .float(28), "variance": .float(12), "step": .float(0.11)], name: "growth")
        let pw = bush.add(.polywire, params: ["radius": .float(0.025), "divs": .int(5)], name: "branches")
        let bark = bush.add(.attribcreate, params: ["name": .string("material"), "class": .string("primitive"), "type": .string("string"), "string": .string("bark")])
        bush.link(ls, to: pw); bush.link(pw, to: bark)
        bush.setDisplay(bark)
        bush.interface = [PromotedParam("seed", value: .int(0), span: 0...100, targets: [.init(node: "growth", param: "seed")]),
                          PromotedParam("generations", value: .int(3), span: 1...6, targets: [.init(node: "growth", param: "generations")])]
        out.append(("bush", ProcAsset(name: "Bush", graph: bush, materials: [MaterialSlot(name: "bark", baseColor: [0.32, 0.25, 0.16, 1], roughness: 0.8)])))
        return out
    }

    /// The Procedural scene's objects: the rock field, the fence behind it, three bushes of their own seeds, a big rock.
    static func sceneFile() -> SceneFile {
        SceneFile(objects: [
            SceneFile.Object(asset: "proc:rock-field", name: "Rock Field", position: [0, 0, 1]),
            SceneFile.Object(asset: "proc:fence", name: "Fence", position: [0, 0, -4.5]),
            SceneFile.Object(asset: "proc:bush?seed=1", name: "Bush 1", position: [-4, 0, -3]),
            SceneFile.Object(asset: "proc:bush?seed=7", name: "Bush 2", position: [0.5, 0, -3.2]),
            SceneFile.Object(asset: "proc:bush?seed=12", name: "Bush 3", position: [4.5, 0, -2.5]),
            SceneFile.Object(asset: "proc:rock?seed=31&size=1.6", name: "Big Rock", position: [5.5, 0.3, 3]),
        ])
    }
}
