// Build an editable procedural asset and print its path. The optional folder overrides Assets/Procedural.
//   Tools/script.py Scripts/build-mesh.swift character [folder]
//   Tools/script.py Scripts/build-mesh.swift human [folder]
//   Tools/script.py Scripts/build-mesh.swift solid [folder]
import Modeling
import Procedural

private func robotMaterials(shell: SIMD4<Float>, accent: SIMD4<Float>, light: SIMD3<Float>) -> [MaterialSlot] {
    [
        MaterialSlot(name: "shell", baseColor: shell, metallic: 0.32, roughness: 0.38),
        MaterialSlot(name: "frame", baseColor: [0.035, 0.05, 0.065, 1], metallic: 0.52, roughness: 0.44),
        MaterialSlot(name: "alloy", baseColor: [0.48, 0.54, 0.57, 1], metallic: 0.85, roughness: 0.3),
        MaterialSlot(name: "accent", baseColor: accent, metallic: 0.22, roughness: 0.4),
        MaterialSlot(name: "optic", baseColor: SIMD4(light, 1), metallic: 0.1, roughness: 0.22, emission: light * 1.6)
    ]
}

private func serviceRobot(shoulderWidth: Float = 0.72, legLength: Float = 0.92) throws -> ProcAsset {
    typealias Part = ProcMeshBuilder.Part
    typealias Vector = ProcMeshBuilder.Vector3

    enum Finish: String, CaseIterable { case shell, frame, alloy, accent, optic }

    struct FinishedPiece {
        let primitive: Part
        let surface: Part
        let finish: Finish

        var center: Vector { primitive.center }
        var height: ProcMeshBuilder.Scalar { primitive.height }
    }

    let mesh = ProcMeshBuilder()
    let width = try mesh.scalar("shoulder_width", default: shoulderWidth, span: 0.5...1.2)
    let hipHeight = try mesh.scalar("leg_length", default: legLength, span: 0.5...1.4)
    let palette = robotMaterials(shell: [0.93, 0.46, 0.055, 1], accent: [0.9, 0.85, 0.63, 1], light: [0.35, 0.95, 0.80])

    // Joints read the primitive. Material merges consume its grouped surface.
    func finish(_ primitive: Part, named name: String, material: Finish, bevel: Float = 0) throws -> FinishedPiece {
        let surface = bevel > 0 ? try primitive.beveled(bevel, segments: 2, named: "bevel_" + name) : primitive
        let group = try surface.grouped(name, named: "group_" + name)
        return FinishedPiece(primitive: primitive, surface: group, finish: material)
    }
    func box(_ name: String, _ material: Finish, size: Vector, at center: Vector, bevel: Float = 0) throws -> FinishedPiece {
        let body = try mesh.box(name, width: size.x, height: size.y, depth: size.z, center: center)
        return try finish(body, named: name, material: material, bevel: bevel)
    }
    func ball(_ name: String, _ material: Finish, radii: Vector, at center: Vector) throws -> FinishedPiece {
        let body = try mesh.ellipsoid(name, radii: radii, center: center)
        return try finish(body, named: name, material: material)
    }
    func piston(_ name: String, _ material: Finish, top: Float, bottom: Float,
                height: any ProcScalarOperand, at center: Vector) throws -> FinishedPiece {
        let body = try mesh.taperedCylinder(name, topRadius: top, bottomRadius: bottom, height: height, center: center)
        return try finish(body, named: name, material: material)
    }
    func offset(_ part: FinishedPiece, x: (any ProcScalarOperand)? = nil, y: (any ProcScalarOperand)? = nil,
                z: (any ProcScalarOperand)? = nil) -> Vector {
        let c = part.center
        return Vector(x.map { c.x + $0 } ?? c.x, y.map { c.y + $0 } ?? c.y, z.map { c.z + $0 } ?? c.z)
    }

    @ProcMeshBuilder.PartListBuilder<FinishedPiece>
    func pieces() throws -> [FinishedPiece] {
        let pelvis = try box("pelvis", .frame, size: Vector(width * 0.72, 0.16, 0.25), at: Vector(0, hipHeight), bevel: 0.025)
        pelvis
        let waist = try piston("waist_bearing", .alloy, top: 0.15, bottom: 0.16, height: 0.16,
                               at: offset(pelvis, y: pelvis.height / 2 + 0.04))
        waist
        let torso = try box("torso", .shell, size: Vector(width, 0.47, 0.38),
                            at: offset(waist, y: waist.height / 2 + 0.20), bevel: 0.055)
        torso
        let panel = try box("chest_panel", .frame, size: Vector(width * 0.62, 0.22, 0.025),
                            at: offset(torso, z: 0.19), bevel: 0.012)
        panel
        for n in 0..<3 {
            try box("grille_\(n)", .alloy, size: Vector(width * 0.27, 0.012, 0.018),
                    at: offset(panel, x: width * -0.09, y: Float(n - 1) * 0.04, z: 0.019))
        }
        try ball("status_lamp", .optic, radii: Vector(0.024, 0.024, 0.012),
                 at: offset(panel, x: width * 0.19, z: 0.023))
        let neck = try piston("neck", .alloy, top: 0.09, bottom: 0.11, height: 0.14,
                              at: offset(torso, y: torso.height / 2 + 0.035))
        neck
        let head = try box("head", .shell, size: Vector(0.45, 0.27, 0.31),
                           at: offset(neck, y: neck.height / 2 + 0.12, z: 0.005), bevel: 0.055)
        head
        let visor = try box("visor", .frame, size: Vector(0.38, 0.15, 0.035), at: offset(head, z: 0.15), bevel: 0.016)
        visor
        try box("chin_guard", .accent, size: Vector(0.26, 0.027, 0.04), at: offset(head, y: -0.10, z: 0.133), bevel: 0.01)

        for (side, sign) in [("left", Float(-1)), ("right", 1)] {
            let prefix = side + "_"
            let hip = offset(pelvis, x: sign * width * 0.245)
            let boot = try box(prefix + "boot", .frame, size: Vector(0.20, 0.15, 0.32),
                               at: Vector(hip.x, 0.075, hip.z + 0.048), bevel: 0.026)
            boot
            try box(prefix + "toe_cap", .accent, size: Vector(0.187, 0.055, 0.12),
                    at: offset(boot, y: 0.027, z: 0.092), bevel: 0.017)
            let ankle = try ball(prefix + "ankle", .alloy, radii: Vector(0.072, 0.071, 0.070),
                                 at: offset(boot, y: boot.height / 2, z: -0.048))
            ankle
            let knee = try ball(prefix + "knee", .frame, radii: Vector(0.09, 0.083, 0.092),
                                at: Vector(hip.x, (hip.y + ankle.center.y) / 2, hip.z))
            knee
            let shin = try piston(prefix + "leg", .alloy, top: 0.082, bottom: 0.057,
                                  height: knee.center.y - ankle.center.y,
                                  at: Vector(knee.center.x, (knee.center.y + ankle.center.y) / 2, knee.center.z))
            shin
            try box(prefix + "shin_cover", .shell, size: Vector(0.165, shin.height * 0.76, 0.115),
                    at: offset(shin, z: 0.035), bevel: 0.017)
            try piston(prefix + "thigh", .accent, top: 0.10, bottom: 0.069, height: hip.y - knee.center.y,
                       at: Vector(hip.x, (hip.y + knee.center.y) / 2, hip.z))

            let shoulder = try ball(prefix + "shoulder", .frame, radii: Vector(0.112, 0.108, 0.11),
                                    at: offset(torso, x: sign * (width / 2 + 0.075), y: 0.10))
            shoulder
            let arm = try piston(prefix + "arm", .alloy, top: 0.068, bottom: 0.054, height: 0.23,
                                 at: offset(shoulder, y: -0.12))
            arm
            let elbow = try ball(prefix + "elbow", .frame, radii: Vector(0.074, 0.067, 0.076),
                                 at: offset(arm, y: arm.height / -2 - 0.01))
            elbow
            let forearm = try box(prefix + "forearm", .shell, size: Vector(0.146, 0.20, 0.15),
                                  at: offset(elbow, y: -0.125), bevel: 0.027)
            forearm
            let hand = try box(prefix + "hand", .frame, size: Vector(0.138, 0.088, 0.145),
                               at: offset(forearm, y: forearm.height / -2 - 0.025, z: 0.003), bevel: 0.015)
            hand
            for (jaw, dz) in [("front", Float(0.047)), ("rear", -0.053)] {
                try box(prefix + jaw + "_jaw", .alloy, size: Vector(0.095, 0.080, 0.035),
                        at: offset(hand, y: hand.height / -2 - 0.016, z: dz), bevel: 0.009)
            }
            try ball(prefix + "optic", .optic, radii: Vector(0.044, 0.045, 0.011),
                     at: offset(visor, x: sign * 0.104, z: 0.022))
        }
    }

    let surfaces = try pieces()
    let assembly = try mesh.merge(named: "service_robot") {
        for finish in Finish.allCases {
            let batch = try mesh.merge(named: "pieces_" + finish.rawValue) {
                for piece in surfaces where piece.finish == finish {
                    piece.surface
                }
            }
            try batch.material(finish.rawValue, named: "paint_" + finish.rawValue)
        }
    }
    return try ProcAsset(name: "Service Robot", graph: mesh.build(output: assembly), materials: palette)
}

private func solid() throws -> ProcGraph {
    let mesh = ProcMeshBuilder()
    let thickness = try mesh.scalar("thickness", default: 0.35, span: 0.1...0.8)
    let diameter = try mesh.scalar("bore_diameter", default: 0.55, span: 0.2...1.0)

    let plate = try mesh.box("plate", width: 2, height: thickness, depth: 1.4)
    // Keep both ends of the cutter outside the plate as its thickness changes.
    let cutter = try mesh.cylinder("bore", radius: diameter / 2, height: thickness + 0.2)
    let drilled = try plate.subtracting(cutter, named: "drill_plate")
    return try mesh.build(output: drilled)
}

private func humanoidRobot() throws -> ProcAsset {
    let mesh = ProcMeshBuilder()
    let shell = try mesh.humanoidRobot()
    let palette = robotMaterials(shell: [0.86, 0.89, 0.85, 1], accent: [0.90, 0.24, 0.06, 1], light: [0.07, 0.78, 1])
    return try ProcAsset(name: "Humanoid Robot", graph: mesh.build(output: shell), materials: palette)
}

func run(_ run: ScriptRun) throws {
    let kind = run.arguments.first ?? "character"
    let usage = "Usage: build-mesh.swift character|human|solid [destination folder]"
    guard run.arguments.count <= 2 else { throw ProcCookError(usage) }
    let asset: ProcAsset
    switch kind {
    case "character": asset = try serviceRobot()
    case "human": asset = try humanoidRobot()
    case "solid": asset = try ProcAsset(name: "Drilled Plate", graph: solid())
    default: throw ProcCookError(usage)
    }
    let folder = run.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ProcStore.folder
    let slug = "builder-\(kind)"
    guard let url = ProcStore.url(slug, in: folder) else {
        throw ProcCookError("The procedural library is disabled. Supply a destination folder.")
    }
    try ProcStore.write(asset, slug: slug, in: folder)
    print(url.path)
}
