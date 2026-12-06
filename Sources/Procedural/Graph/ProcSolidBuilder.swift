import Foundation

/// A dimension supplied to a solid primitive, either a Swift number or a live graph expression.
package protocol ProcScalarOperand {
    var procScalar: ProcMeshBuilder.Scalar { get }
}

extension Float: ProcScalarOperand {
    package var procScalar: ProcMeshBuilder.Scalar { .init(self) }
}

extension Double: ProcScalarOperand {
    package var procScalar: ProcMeshBuilder.Scalar { .init(Float(self)) }
}

extension Int: ProcScalarOperand {
    package var procScalar: ProcMeshBuilder.Scalar { .init(Float(self)) }
}

extension ProcMeshBuilder {
    /// The literal stored in a node, plus an optional expression for the cooker to evaluate on edits.
    struct BoundScalar {
        let value: Float
        var rule: String?
        var source: String { rule ?? String(value) }

        init(_ value: Float, rule: String? = nil) throws {
            guard value.isFinite else { throw ProcGraph.EditError("A dimension must be finite") }
            self.value = value
            self.rule = rule
        }
    }

    /// Arithmetic composes dependencies. Binding a dimension writes the ordinary editable graph channels.
    package class Scalar: ProcScalarOperand {
        let bind: (ProcMeshBuilder) throws -> BoundScalar
        package var procScalar: Scalar { self }

        init(bind: @escaping (ProcMeshBuilder) throws -> BoundScalar) { self.bind = bind }
        package init(_ value: Float) { bind = { _ in try BoundScalar(value) } }

        private static func binary(_ lhs: any ProcScalarOperand, _ op: String, _ rhs: any ProcScalarOperand,
                                   _ evaluate: @escaping (Float, Float) -> Float) -> Scalar {
            let left = lhs.procScalar, right = rhs.procScalar
            return Scalar { builder in
                let a = try left.bind(builder), b = try right.bind(builder)
                let rule = a.rule == nil && b.rule == nil ? nil : "(\(a.source) \(op) \(b.source))"
                return try BoundScalar(evaluate(a.value, b.value), rule: rule)
            }
        }

        package static func + (lhs: Scalar, rhs: any ProcScalarOperand) -> Scalar { binary(lhs, "+", rhs, +) }
        package static func - (lhs: Scalar, rhs: any ProcScalarOperand) -> Scalar { binary(lhs, "-", rhs, -) }
        package static func * (lhs: Scalar, rhs: any ProcScalarOperand) -> Scalar { binary(lhs, "*", rhs, *) }
        package static func / (lhs: Scalar, rhs: any ProcScalarOperand) -> Scalar { binary(lhs, "/", rhs, /) }

        package static func + (lhs: some Numeric & ProcScalarOperand, rhs: Scalar) -> Scalar { binary(lhs, "+", rhs, +) }
        package static func - (lhs: some Numeric & ProcScalarOperand, rhs: Scalar) -> Scalar { binary(lhs, "-", rhs, -) }
        package static func * (lhs: some Numeric & ProcScalarOperand, rhs: Scalar) -> Scalar { binary(lhs, "*", rhs, *) }
        package static func / (lhs: some Numeric & ProcScalarOperand, rhs: Scalar) -> Scalar { binary(lhs, "/", rhs, /) }
    }

    /// Three literal or driven dimensions, used for centers, sizes and radii.
    package struct Vector3 {
        package let x, y, z: Scalar

        package init(_ x: any ProcScalarOperand = 0, _ y: any ProcScalarOperand = 0, _ z: any ProcScalarOperand = 0) {
            self.x = x.procScalar
            self.y = y.procScalar
            self.z = z.procScalar
        }

        func bind(_ param: String, in builder: ProcMeshBuilder) throws
            -> (value: SIMD3<Float>, channels: [(String, BoundScalar)]) {
            let a = try x.bind(builder), b = try y.bind(builder), c = try z.bind(builder)
            return ([a.value, b.value, c.value], [(param + "x", a), (param + "y", b), (param + "z", c)])
        }
    }

    /// Writes literal parameters for editing and a live rule on each driven component.
    func drivenNode(_ kind: ProcNodeKind, named name: String, inputs: [Part] = [],
                    params: [String: ProcParam], channels: [(String, BoundScalar)]) throws -> Part {
        try transaction {
            let part = try node(kind, named: name, inputs: inputs, params: params)
            for (channel, scalar) in channels {
                if let rule = scalar.rule { try part.expression(channel, rule) }
            }
            return part
        }
    }

    private func primitive(_ kind: ProcNodeKind, named name: String, center: Vector3,
                           params: [String: ProcParam], channels: [(String, BoundScalar)]) throws -> Part {
        let position = try center.bind("t", in: self)
        var values = params
        if position.value != .zero { values["t"] = .vec3(position.value) }
        return try drivenNode(kind, named: name, params: values, channels: channels + position.channels)
    }

    /// A box with width on X, height on Y and depth on Z.
    package func box(_ name: String, width: any ProcScalarOperand, height: any ProcScalarOperand,
                     depth: any ProcScalarOperand, center: Vector3 = .init()) throws -> Part {
        let size = try Vector3(width, height, depth).bind("size", in: self)
        return try primitive(.box, named: name, center: center, params: ["size": .vec3(size.value)], channels: size.channels)
    }

    package func ellipsoid(_ name: String, radii: Vector3, center: Vector3, segments: Int = 16, rows: Int = 9) throws -> Part {
        guard segments >= 3, rows >= 3 else { throw ProcGraph.EditError("An ellipsoid requires at least three segments and rows") }
        let radius = try radii.bind("rad", in: self)
        return try primitive(.sphere, named: name, center: center,
                             params: ["rad": .vec3(radius.value), "cols": .int(segments), "rows": .int(rows)],
                             channels: radius.channels)
    }

    /// A capped cylinder along Y. Both rings follow the radius.
    package func cylinder(_ name: String, radius: any ProcScalarOperand, height: any ProcScalarOperand,
                          segments: Int = 32) throws -> Part {
        try taperedCylinder(name, topRadius: radius, bottomRadius: radius, height: height, center: .init(), segments: segments)
    }

    package func taperedCylinder(_ name: String, topRadius: any ProcScalarOperand, bottomRadius: any ProcScalarOperand,
                                 height: any ProcScalarOperand, center: Vector3, segments: Int = 16) throws -> Part {
        guard segments >= 3 else { throw ProcGraph.EditError("A cylinder requires at least three segments") }
        let top = try topRadius.procScalar.bind(self), bottom = try bottomRadius.procScalar.bind(self)
        let length = try height.procScalar.bind(self)
        return try primitive(.tube, named: name, center: center,
                             params: ["rad": .vec2([top.value, bottom.value]), "height": .float(length.value),
                                      "cols": .int(segments), "caps": .bool(true)],
                             channels: [("radx", top), ("rady", bottom), ("height", length)])
    }
}
