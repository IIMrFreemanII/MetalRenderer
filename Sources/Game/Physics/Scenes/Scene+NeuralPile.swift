import EngineCore
import Foundation
import NeuralPhysics
import Physics
import simd
import MetalRenderer

/// The neural pile: one of the learned surrogate's piles (NeuralPhysics' `PileScene.spec`, by `pileSeed`; a far one
/// with `pileFar`), boxes, spheres and cylinders dropped, spilled or stacked over its statics, stepped by the network
/// (`PhysicsSettings.stepper`, Scene+NeuralPhysics.swift) or by the solver. Its world is the training world of that
/// seed body for body (NeuralPileTests): the same shapes, poses, masses and frictions, the statics' frictions, 16
/// substeps, and its shots' balls after the bodies. Its shots and blasts are the world's commands at their steps (a
/// replay does them again); its scripted grab is left out (the mouse's is the app's). Then a pool of balls the player's
/// shots take (NeuralPilePlayer), the training ball, disabled until shot.
extension Scene {
    /// The pool of balls the player's shots take: the world's last bodies (after the pile's and its shots' balls).
    static let neuralPileShotPool = 16

    func buildNeuralPile(_ physics: PhysicsSettings) {
        let mix: PileMix = [.classic, .all, .heldOut][physics.pileShapes.rawValue]
        var spec = PileScene.spec(seed: UInt64(max(physics.pileSeed, 0)), far: physics.pileFar, mix: mix)
        if physics.pileBodies > 0 { spec = PileScene.tiled(spec, count: physics.pileBodies) }
        spec.grab = nil
        self.physics = PhysicsWorld(substeps: 16)   // (the training world's, whatever the panel's Substeps say)

        skyColor = [0.02, 0.02, 0.025]
        let floor = addPBRMaterial(baseColor: [0.16, 0.16, 0.17], metallic: 0, roughness: 0.35)
        let stone = addPBRMaterial(baseColor: [0.55, 0.56, 0.58], metallic: 0, roughness: 0.5)
        object("Floor") {
            // (Wide: bodies that roll off stay on the plane, and would seem to float past a smaller floor's edge.)
            addInstance(sdf: addSDFShape(SDFShape(.box(halfExtents: [40, 0.05, 40]))), floor, translate([0, -0.05, 0]))
        }

        // The statics, as PileScene.world adds them (the same order, frictions and restitutions).
        beginObject("Statics")
        for (k, s) in spec.statics.enumerated() {
            func fixed(_ shape: SDFShape, _ transform: float4x4) {
                let i = addSDFShape(shape)
                addInstance(sdf: i, stone, transform)
                addStaticCollider(sdf: i, transform, friction: 0.6, restitution: 0.2)
            }
            switch s {
            case .plane:
                addStaticPlane(point: .zero, normal: [0, 1, 0])
            case .box(let h, let t), .ramp(let h, let t):
                fixed(SDFShape(.box(halfExtents: h)), t)
            case .bowl(let r, let t):
                fixed(SDFShape([SDFShape.Node(.box(halfExtents: [1.1 * r, 0.35, 1.1 * r])),
                                SDFShape.Node(.sphere(radius: r), .subtract, at: [0, 0.35 + 0.5 * r, 0])]), t)
            case .heightfield(let lo, let cell, let side, let heights):
                physicsWorld().addStaticHeightfield(lo: lo, cell: cell, side: side, heights: heights)
                let mesh = addMesh(Scene.heightfieldMesh(lo: lo, cell: cell, side: side, heights: heights), label: "Heightfield \(k)")
                addInstance(mesh, stone, matrix_identity_float4x4)
            case .compound(let shape, let t):
                fixed(shape, t)
            }
        }
        endObject()

        // The meshes' grids (PileScene.volumes), when a body is one: the scene's volumes from `volumeBase` on, and the
        // world's (its shapes are built from them).
        let volumeBase = sdfVolumes.count
        if spec.bodies.contains(where: { if case .volume = $0.shape { return true } else { return false } }) {
            for g in PileScene.volumes.grids { _ = addSDFVolume(g) }
            physicsWorld().setVolumes(sdfVolumes)
        }

        // The bodies, each its own shape (their sizes are drawn per body), coloured by kind.
        let palette: [[SIMD3<Float>]] = [[[0.95, 0.6, 0.1], [0.85, 0.45, 0.12], [0.98, 0.75, 0.3]],   // boxes
                                         [[0.8, 0.12, 0.08], [0.9, 0.3, 0.25], [0.65, 0.1, 0.15]],    // spheres
                                         [[0.12, 0.3, 0.75], [0.15, 0.5, 0.65], [0.3, 0.4, 0.85]],    // cylinders
                                         [[0.2, 0.65, 0.3], [0.3, 0.75, 0.4], [0.15, 0.5, 0.25]],     // capsules
                                         [[0.75, 0.2, 0.6], [0.85, 0.35, 0.7], [0.6, 0.15, 0.5]],     // cones
                                         [[0.9, 0.85, 0.2], [0.95, 0.9, 0.4], [0.8, 0.7, 0.15]],      // tori
                                         [[0.5, 0.55, 0.6], [0.62, 0.66, 0.7], [0.42, 0.45, 0.5]],    // cells
                                         [[0.45, 0.33, 0.22], [0.55, 0.42, 0.3], [0.38, 0.28, 0.2]]]  // volumes (rocks)
        let materials = palette.map { $0.map { addPBRMaterial(baseColor: $0, metallic: 0, roughness: 0.35) } }
        beginObject("Pile")
        for (i, b) in spec.bodies.enumerated() {
            let kind: Int, sdf: SDFShape
            switch b.shape {
            case .box: kind = 0
            case .sphere: kind = 1
            case .cylinder: kind = 2
            case .capsule: kind = 3
            case .cone: kind = 4
            case .torus: kind = 5
            case .cell: kind = 6
            case .volume: kind = 7
            }
            if case .volume(let v, let scale) = b.shape {
                sdf = SDFShape([SDFShape.Node(.volume(volumeBase + v), scale: scale)])
            } else {
                sdf = b.shape.sdf
            }
            addBody(sdf: addSDFShape(sdf), materials[kind][i % 3], b.transform, density: b.density, friction: b.friction,
                    restitution: b.restitution, velocity: b.velocity, spin: b.spin)
        }
        endObject()

        // The shots' balls (the seed's, where they start, then the player's pool), disabled until a shot sends them,
        // and the seed's shots and blasts as the world's commands.
        beginObject("Shots")
        let ball = PileScene.shotBall, iron = addPBRMaterial(baseColor: [0.85, 0.85, 0.9], metallic: 1, roughness: 0.25)
        let sphere = addSDFShape(SDFShape(.sphere(radius: ball.radius)))
        let world = physicsWorld()
        func addBall(_ at: SIMD3<Float>) -> Int {
            let k = world.bodies.count
            _ = addBody(sdf: sphere, iron, translate(at), density: ball.density, friction: ball.friction, restitution: ball.restitution)
            world.disable(k)
            return k
        }
        for e in spec.events {
            switch e {
            case .shot(let step, let body, let origin, let direction, let speed):
                precondition(addBall(origin) == body, "the shots' balls follow the pile's bodies")
                world.command(.shoot, body: body, origin: origin, direction: direction, magnitude: speed, at: step)
            case .blast(let step, let origin, let radius, let push):
                world.command(.blast, origin: origin, radius: radius, magnitude: push, at: step, steps: 1)
            }
        }
        for _ in 0..<Scene.neuralPileShotPool { _ = addBall([0, -50, 0]) }
        endObject()

        defaultCamera = Scene.demoCamera(.neuralPile)!
        beginObject("Lights")
        defer { endObject() }
        addLight(.rect(width: 6, height: 3), color: SIMD3<Float>(1.0, 0.96, 0.9) * 4, motion: .constant) { _ in
            LightPose(position: [0, 6, 0], direction: [0, -1, 0], tangent: [1, 0, 0])
        }
        let kit = Kit(self)
        for (colour, position) in [(SIMD3<Float>(1.0, 0.8, 0.6), SIMD3<Float>(-5, 3.5, 4)), (SIMD3<Float>(0.7, 0.85, 1.0), SIMD3<Float>(5, 4, -4))] {
            addLight(.sphere(radius: 0.1), color: colour * 6, proxyMesh: kit.sphere, motion: .constant) { _ in LightPose(position: position) }
        }
    }

    /// A heightfield's surface (`side` samples `cell` apart from `lo`, rows along z) as a mesh.
    static func heightfieldMesh(lo: SIMD2<Float>, cell: Float, side: SIMD2<Int>, heights: [Float]) -> MeshGeometry {
        let nx = side.x, nz = side.y
        func h(_ i: Int, _ j: Int) -> Float { heights[min(max(j, 0), nz - 1) * nx + min(max(i, 0), nx - 1)] }
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], indices: [UInt32] = []
        for j in 0..<nz {
            for i in 0..<nx {
                positions.append([lo.x + Float(i) * cell, h(i, j), lo.y + Float(j) * cell])
                normals.append(normalize(SIMD3(h(i - 1, j) - h(i + 1, j), 2 * cell, h(i, j - 1) - h(i, j + 1))))
            }
        }
        for j in 0..<(nz - 1) {
            for i in 0..<(nx - 1) {
                let a = UInt32(j * nx + i), b = a + 1, c = a + UInt32(nx), d = c + 1
                indices += [a, c, b, b, c, d]
            }
        }
        return (positions, normals, indices)
    }
}
