extension ProcMeshBuilder {
    package enum LoftCaps {
        case open, polygon
        /// Pair each outer-edge sample with its corresponding sample on the reversed inner edge.
        case strip
    }

    /// Joins matching perimeter samples on successive closed sections. Each section starts at the same
    /// landmark and winds counterclockwise looking from the last section toward the first. Omit the
    /// repeated closing sample. Set `capped` to false to leave both ends open.
    package func loft(_ name: String, sections: [[SIMD3<Float>]], capped: Bool = true) throws -> Part {
        try loft(name, sections: sections, caps: capped ? .polygon : .open)
    }

    package func loft(_ name: String, sections: [[SIMD3<Float>]], caps: LoftCaps) throws -> Part {
        guard let width = sections.first?.count, sections.allSatisfy({ $0.count == width }) else {
            throw ProcGraph.EditError("Loft sections need matching sample counts")
        }
        let points = sections.flatMap { $0 }
        do { try LoftNode.validate(points, width: width, stripCaps: caps == .strip) }
        catch { throw ProcGraph.EditError("Loft " + name + ": " + String(describing: error)) }
        var params: [String: ProcParam] = ["points": .points(points), "columns": .int(width), "caps": .bool(caps != .open)]
        if caps == .strip { params["stripcaps"] = .bool(true) }
        return try node(.loft, named: name, params: params)
    }
}
