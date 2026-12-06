import simd

extension BotConceptDesign.Part {
    /// Tag each installed instance after mirroring, so the modeller, rig and drawing checker
    /// see the same part identity. Paired head fittings share their central Head owner.
    func boundInstances(_ geometry: ProcMeshBuilder.Part) throws -> [ProcMeshBuilder.Part] {
        func tagged(_ shape: ProcMeshBuilder.Part, id: String, bone: String) throws -> ProcMeshBuilder.Part {
            try shape.then(.attribcreate, named: "identify_" + id, params: [
                "class": .string("primitive"), "name": .string("part"), "type": .string("string"), "string": .string(id)])
                .then(.attribcreate, named: "bind_" + id, params: [
                    "class": .string("primitive"), "name": .string("bone"), "type": .string("string"), "string": .string(bone)])
        }
        switch side {
        case "center": return [try tagged(geometry, id: id, bone: bone)]
        case "pair":
            let other = try geometry.then(.mirror, named: "mirror_" + id, params: ["keeporiginal": .bool(false)])
            let opposite = bone.hasPrefix("Left") ? "Right" + bone.dropFirst(4) : bone
            return try [tagged(geometry, id: "left_" + id, bone: bone), tagged(other, id: "right_" + id, bone: opposite)]
        default: throw ProcGraph.EditError("Unknown mounting side for " + id)
        }
    }

    /// Inspection offsets are in metres at design size, before scaling and posing the robot.
    /// Paired fittings move along their own transverse axle when the assembly is opened.
    fileprivate var explodedOffset: SIMD3<Float> {
        switch id {
        case "crown_shell": [0, 0.095, 0]
        case "visor_lens", "visor_light": [0, 0, 0.25]
        case "sensor_bar", "sensor_lens_inner", "sensor_lens_outer": [0, 0, 0.105]
        case "temple_disc": [0.11, 0, 0]
        case "temple_bezel": [0.07, 0, 0]
        case "temple_shaft": [0.035, 0, 0]
        case "neck_collar": [0, -0.055, 0]
        default: .zero
        }
    }
}

extension BotConceptDesign {
    func finished(_ batches: [String: [ProcMeshBuilder.Part]], name: String,
                  in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        try builder.merge(named: name) {
            for slot in Self.finishes {
                if let shapes = batches[slot.name] {
                    try builder.merge(shapes, named: name + "_pieces_" + slot.name)
                        .material(slot.name, named: name + "_finish_" + slot.name)
                }
            }
        }
    }

    func detailedHead(profiles: [String: [[Float?]]], collarDeckLip: [SIMD3<Float>], separation: ProcMeshBuilder.Scalar,
                      in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        guard let headRows = profiles["head"] else { throw ProcGraph.EditError("Missing head elevation profile") }
        let exterior = try BotConceptHeadExterior(design: self, profiles: profiles)
        var batches: [String: [ProcMeshBuilder.Part]] = [:]
        for part in parts where part.group == "Head" {
            guard Self.finishes.contains(where: { $0.name == part.material }) else {
                throw ProcGraph.EditError("Unknown head finish on " + part.id)
            }
            guard var shape = try exterior.geometry(for: part, in: builder)
                    ?? BotConceptHeadMechanism.geometry(for: part, design: self, headProfile: headRows, collarDeckLip: collarDeckLip, in: builder) else {
                throw ProcGraph.EditError("Missing blueprint head part " + part.id)
            }
            let offset = part.explodedOffset
            if offset != .zero {
                shape = try shape.offset(by: .init(separation * offset.x, separation * offset.y, separation * offset.z),
                                         named: "separate_" + part.id)
            }
            batches[part.material, default: []] += try part.boundInstances(shape)
        }
        return try finished(batches, name: "head_assembly", in: builder)
    }
}
