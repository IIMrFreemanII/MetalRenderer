import Buildings
import MetalRenderer
import Procedural
import XCTest

final class ProceduralShowcaseTests: XCTestCase {
    func testDefaultShowcaseHasASelectablePlacementForEveryExhibit() throws {
        let kind = SceneKind("proceduralshowcase")
        XCTAssertTrue(SceneRegistry.kinds.contains(kind))
        XCTAssertEqual(kind.title, "Procedural showcase")
        let defaults = try XCTUnwrap(kind.definition.defaultPlacements)
        let file = defaults()
        XCTAssertEqual(file.objects, defaults().objects, "Opening the default layout again preserves all placements")

        let settings = SceneSettings(kind: kind)
        let scene: Scene
        if SceneFile(kind) == nil {
            scene = Scene(settings)
        } else {
            // Exercise the shipped layout even when a developer has saved personal edits to this scene.
            scene = Scene(settings) { s in
                kind.definition.build(s)
                s.place(file)
            }
        }
        let placed = try XCTUnwrap(scene.placed)
        XCTAssertEqual(placed.file.objects, file.objects)
        XCTAssertEqual(Set(file.objects.map(\.name)).count, file.objects.count)
        XCTAssertTrue(file.objects.allSatisfy { !$0.name.isEmpty })

        let furniture = file.objects.compactMap { FurniturePreset(asset: $0.asset)?.kind }
        let procedural = file.objects.compactMap { object -> String? in
            guard object.asset.hasPrefix("proc:") else { return nil }
            return ProcAssetReference(String(object.asset.dropFirst(5))).slug
        }
        let assets = ["botconcept-blockout", "builder-character", "builder-human", "builder-solid", "bush", "fence", "rock", "rock-field"]
        XCTAssertEqual(furniture.map(\.rawValue).sorted(), FurnitureItem.Kind.allCases.map(\.rawValue).sorted())
        XCTAssertEqual(procedural.sorted(), assets.sorted())
        XCTAssertEqual(file.objects.count, FurnitureItem.Kind.allCases.count + assets.count)

        XCTAssertEqual(placed.instances.count, file.objects.count)
        for (object, group) in placed.instances.enumerated() {
            XCTAssertFalse(group.isEmpty, "Exhibit \(object) needs visible geometry to pick")
            for instance in group {
                XCTAssertTrue(scene.instances.indices.contains(instance))
                XCTAssertEqual(placed.object(of: instance), object, "Every part must select its own exhibit")
            }
        }
    }
}
