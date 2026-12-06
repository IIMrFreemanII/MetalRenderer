import Modeling

extension ProcAsset {
    /// A noise-displaced icosphere with independently editable shape seed and uniform size.
    package static func rock(seed: Int = 0, size: Float = 0.6) throws -> Self {
        let mesh = ProcMeshBuilder()
        let shapeSeed = try mesh.integer("seed", default: seed, span: 0...100)
        let rockSize = try mesh.scalar("size", default: size, span: 0.1...3)

        let shape = try mesh.icosphere("shape", radii: [1, 0.7, 1], frequency: 3)
        let bumps = try shape.displacedAlongNormals(amplitude: 0.35, frequency: 1.3, octaves: 4,
                                                    seed: shapeSeed, named: "bumps")
        let rock = try bumps.uniformlyScaled(by: rockSize, named: "size")
        let stone = MaterialSlot(name: "Material", baseColor: [0.3, 0.28, 0.25, 1], roughness: 0.8)
        return try Self(name: "Rock", graph: mesh.build(output: rock), materials: [stone])
    }

    /// A relaxed scatter of references to the rock asset. The field seed controls placement;
    /// rockSeed and rockSize control the mesh shared by every instance.
    package static func rockField(seed: Int = 2, count: Int = 40, rockSeed: Int = 0,
                                  rockSize: Float = 0.6) throws -> Self {
        guard rockSize.isFinite else { throw ProcGraph.EditError("Rock size must be finite") }
        var prototype = ProcAssetReference(slug: "rock")
        if rockSeed != 0 { prototype.values["seed"] = String(rockSeed) }
        if rockSize != 0.6 { prototype.values["size"] = String(rockSize) }

        let mesh = ProcMeshBuilder()
        let instanceCount = try mesh.integer("count", default: count, span: 0...400)
        let placementSeed = try mesh.integer("seed", default: seed, span: 0...100)

        let ground = try mesh.grid("ground", size: [14, 8], rows: 4, columns: 6)
        let spots = try ground.scattered(count: instanceCount, seed: placementSeed, relaxIterations: 3, named: "spots")
        let scaled = try spots.randomizedInstanceScale(0.3...1.2, seed: 5, named: "attribrandomize1")
        let oriented = try scaled.randomizedInstanceOrientation(seed: 9, named: "attribrandomize2")
        let instances = try oriented.instancing(prototype, named: "attribcreate1")
        return try Self(name: "Rock Field", graph: mesh.build(output: instances))
    }
}
