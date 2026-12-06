import Buildings
import MetalRenderer
import simd

extension GameScenes {
    /// The furniture faces the camera, with the tallest pieces behind the smaller ones.
    /// The front aisle holds the procedural assets, leaving space for the field and fence.
    static func proceduralShowcaseLayout() -> SceneFile {
        let rows: [[FurnitureItem.Kind]] = [
            [.rack, .bookcase, .kitchen, .fridge, .wardrobe, .shower, .tallPlant],
            [.deskCluster, .counter, .reception, .meetingTable, .cubicle, .desk, .coatRack],
            [.bed, .single, .sofa, .armchair, .diningTable, .bench, .bath],
            [.nightstand, .coffeeTable, .tvUnit, .chair, .officeChair, .basin, .wc],
            [.pallet, .boxes, .rug, .frame, .plant],
        ]
        var objects: [SceneFile.Object] = []
        for (row, kinds) in rows.enumerated() {
            for (column, kind) in kinds.enumerated() {
                let preset = FurniturePreset(kind)
                let x = (Float(column) - Float(kinds.count - 1) / 2) * 3.25
                let z = -6.6 + Float(row) * 2.65
                var object = SceneFile.Object(asset: preset.asset, name: preset.title,
                                              position: [x - preset.width / 2, 0, z - preset.depth / 2])
                if kind == .frame {
                    // The interior recipe hangs the picture 1.45 m up a wall. Lay it face up on the stage.
                    object.rotation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
                    object.position.z = z + 1.45
                }
                objects.append(object)
            }
        }

        func exhibit(_ slug: String, _ title: String, x: Float, y: Float = 0, scale: Float = 1) {
            objects.append(SceneFile.Object(asset: "proc:" + slug, name: title, position: [x, y, 7],
                                            scale: SIMD3(repeating: scale)))
        }
        exhibit("rock-field", "Rock field", x: -8.2, scale: 0.38)
        exhibit("rock", "Rock", x: -4.7, y: 0.22)
        exhibit("builder-solid", "Drilled plate", x: -2.7, y: 0.175)
        exhibit("builder-character", "Service robot", x: -0.6)
        exhibit("builder-human", "Humanoid robot", x: 1.3)
        exhibit("bush", "Bush", x: 3.6)
        exhibit("fence", "Fence", x: 7.8, scale: 0.47)
        objects.append(SceneFile.Object(asset: "proc:botconcept-blockout", name: "BotConcept blockout", position: [0.4, 0, 8.6]))
        return SceneFile(objects: objects)
    }
}
