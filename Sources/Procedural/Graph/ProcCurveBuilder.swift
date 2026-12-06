extension ProcMeshBuilder {
    /// An editable open Catmull–Rom path through the supplied control points.
    package func smoothPath(_ name: String, points: [SIMD3<Float>]) throws -> Part {
        guard points.count >= 2, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw ProcGraph.EditError("A smooth path requires at least two finite points")
        }
        return try node(.curve, named: name, params: ["points": .points(points), "type": .string("smooth")])
    }
}

extension ProcMeshBuilder.Part {
    /// Redistributes points along each curve when its path or spacing changes.
    package func resampled(spacing: any ProcScalarOperand, named name: String) throws -> Self {
        let length = try spacing.procScalar.bind(builder)
        return try builder.drivenNode(.resample, named: name, inputs: [self],
                                      params: ["length": .float(length.value)], channels: [("length", length)])
    }

    /// Copies this geometry onto each target point using the native Copy to Points operation.
    package func copied(to points: Self, named name: String) throws -> Self {
        try builder.node(.copytopoints, named: name, inputs: [self, points])
    }

    package func offset(by offset: ProcMeshBuilder.Vector3, named name: String) throws -> Self {
        let translation = try offset.bind("t", in: builder)
        return try builder.drivenNode(.transform, named: name, inputs: [self],
                                      params: ["t": .vec3(translation.value)], channels: translation.channels)
    }

    /// Sweeps a square of the given side length along every input curve.
    package func sweptSquare(width: any ProcScalarOperand, named name: String) throws -> Self {
        let side = try width.procScalar.bind(builder)
        return try builder.drivenNode(.sweep, named: name, inputs: [self],
                                      params: ["surfaceshape": .string("square"), "width": .float(side.value)],
                                      channels: [("width", side)])
    }
}
