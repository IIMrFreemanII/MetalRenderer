import Buildings
import EngineCore
import MetalRenderer
import simd

extension GameScenes {
    static func registerFurniturePrefabs() {
        for kind in FurnitureItem.Kind.allCases {
            let preset = FurniturePreset(kind)
            SceneFile.register(prefab: preset.prefabName) { scene, transform, material in
                let item = preset.make()
                var meshes = MaterialMeshes()
                if let material {
                    item.emit(into: &meshes, frame: matrix_identity_float4x4) { _ in FurnishPalette.linen }
                    return meshes.parts.map { part in
                        let mesh = scene.addMesh(part.mesh.geometry, uvs: part.mesh.uvs, label: preset.title)
                        return scene.addInstance(mesh, material, transform)
                    }
                }

                let style = BuildingStyle()
                let palette = FurnishPalette(InteriorBuilder.Finishes(style, seed: preset.seed), style: style)
                item.emit(into: &meshes, frame: matrix_identity_float4x4) { palette.material($0, fabric: 0) }
                let kit = BuildingKit(scene, textures: false)
                return kit.add(meshes.parts.map { ($0.material, $0.mesh) }, at: transform, label: preset.title)
            }
        }
    }
}
