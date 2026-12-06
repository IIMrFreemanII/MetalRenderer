extension ProcMeshBuilder {
    package func icosphere(_ name: String, radii: SIMD3<Float>, frequency: Int) throws -> Part {
        guard radii.x.isFinite, radii.y.isFinite, radii.z.isFinite, (0...6).contains(frequency) else {
            throw ProcGraph.EditError("An icosphere requires finite radii and a subdivision frequency from 0 to 6")
        }
        return try node(.sphere, named: name, params: ["type": .string("ico"), "rad": .vec3(radii), "freq": .int(frequency)])
    }

    package func grid(_ name: String, size: SIMD2<Float>, rows: Int, columns: Int) throws -> Part {
        guard size.x.isFinite, size.y.isFinite, rows >= 2, columns >= 2 else {
            throw ProcGraph.EditError("A grid requires finite dimensions and at least two rows and columns")
        }
        return try node(.grid, named: name, params: ["size": .vec2(size), "rows": .int(rows), "cols": .int(columns)])
    }
}

extension ProcMeshBuilder.Part {
    package func displacedAlongNormals(amplitude: Float, frequency: Float, octaves: Int,
                                       seed: ProcMeshBuilder.IntegerControl, named name: String) throws -> Self {
        guard amplitude.isFinite, frequency.isFinite, octaves >= 1 else {
            throw ProcGraph.EditError("Normal displacement requires finite amplitude and frequency and at least one octave")
        }
        return try builder.transaction {
            let result = try then(.attribnoise, named: name, params: ["op": .string("alongnormal"), "amp": .float(amplitude),
                                                                      "freq": .float(frequency), "octaves": .int(octaves)])
            try seed.bind(to: result, parameter: "seed")
            return result
        }
    }

    package func uniformlyScaled(by scale: any ProcScalarOperand, named name: String) throws -> Self {
        let factor = try scale.procScalar.bind(builder)
        return try builder.drivenNode(.transform, named: name, inputs: [self], params: ["scale": .float(factor.value)],
                                      channels: [("scale", factor)])
    }

    package func scattered(count: ProcMeshBuilder.IntegerControl, seed: ProcMeshBuilder.IntegerControl,
                           relaxIterations: Int, named name: String) throws -> Self {
        guard relaxIterations >= 0 else { throw ProcGraph.EditError("Scatter relaxation iterations must be nonnegative") }
        return try builder.transaction {
            let result = try then(.scatter, named: name, params: ["attribs": .string(""), "relaxiterations": .int(relaxIterations)])
            try count.bind(to: result, parameter: "npts")
            try seed.bind(to: result, parameter: "seed")
            return result
        }
    }

    package func randomizedInstanceScale(_ range: ClosedRange<Float>, seed: Int, named name: String) throws -> Self {
        guard range.lowerBound.isFinite, range.upperBound.isFinite else {
            throw ProcGraph.EditError("The instance scale range must be finite")
        }
        return try then(.attribrandomize, named: name, params: ["name": .string("pscale"), "dims": .int(1), "seed": .int(seed),
                                                                "min": .vec4([range.lowerBound, 0, 0, 0]),
                                                                "max": .vec4([range.upperBound, 0, 0, 0])])
    }

    package func randomizedInstanceOrientation(seed: Int, named name: String) throws -> Self {
        try then(.attribrandomize, named: name, params: ["name": .string("orient"), "dims": .int(4), "seed": .int(seed),
                                                         "min": .vec4([-1, -1, -1, -1]), "max": .vec4([1, 1, 1, 1])])
    }

    package func instancing(_ asset: ProcAssetReference, named name: String) throws -> Self {
        try then(.attribcreate, named: name, params: ["name": .string("instance"), "type": .string("string"),
                                                      "string": .string(asset.asset)])
    }
}
