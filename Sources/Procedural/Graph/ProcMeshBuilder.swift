import EngineCore
import Foundation

/// Authors an editable procedural network in Swift. Keep a part to edit its source later or to feed
/// several operations from it. Building takes a snapshot; the usual graph cooker evaluates its rules.
package final class ProcMeshBuilder {
    private var graph = ProcGraph()
    private var columnsByRow: [Int: Int] = [:]

    // Rolled-back nodes and controls can reuse graph indices. Handles keep a separate lifetime.
    private var nextHandle = 0
    private var retiredHandles = IndexSet()

    private func newHandle() -> Int {
        defer { nextHandle += 1 }
        return nextHandle
    }

    private func validateHandle(_ handle: Int) throws {
        guard !retiredHandles.contains(handle) else {
            throw ProcGraph.EditError("This handle belongs to a rolled-back operation")
        }
    }

    package init() {}

    /// A compound operation either appends all of its nodes and controls or leaves the builder as it was.
    func transaction(_ append: () throws -> Part) rethrows -> Part {
        let savedGraph = graph, savedColumns = columnsByRow, firstHandle = nextHandle
        do {
            return try append()
        } catch {
            graph = savedGraph
            columnsByRow = savedColumns
            retiredHandles.insert(integersIn: firstHandle..<nextHandle)
            throw error
        }
    }

    /// A stable reference to an operation in this builder. Nodes are appended in construction order.
    package struct Part {
        let builder: ProcMeshBuilder
        fileprivate let index: Int
        fileprivate let row: Int
        fileprivate let handle: Int

        fileprivate var node: ProcNode {
            get throws {
                try builder.validateHandle(handle)
                return builder.graph.nodes[index]
            }
        }

        /// Appends an operation with this part on its first input.
        package func then(_ kind: ProcNodeKind, named name: String, params: [String: ProcParam] = [:]) throws -> Part {
            try builder.node(kind, named: name, inputs: [self], params: params)
        }

        /// Subtracts the cutter from this part using the native Boolean operation.
        package func subtracting(_ cutter: Part, named name: String) throws -> Part {
            try builder.node(.boolean, named: name, inputs: [self, cutter], params: ["operation": .string("subtract")])
        }

        /// Live center of a box, tube or sphere, in the primitive's coordinates.
        package var center: Vector3 { Vector3(channel("tx"), channel("ty"), channel("tz")) }

        /// Live Y dimension of a box or tube.
        package var height: Scalar { channel("height", boxChannel: "sizey") }

        private func channel(_ name: String, boxChannel: String? = nil) -> Scalar {
            Scalar { owner in
                guard owner === builder else { throw ProcGraph.EditError("The referenced part belongs to another builder") }
                let node = try self.node
                let key = node.kind == .box ? boxChannel ?? name : name
                guard [.box, .tube, .sphere].contains(node.kind),
                      let (spec, component) = ProcExprContext.locate(key, in: node) else {
                    throw ProcGraph.EditError("\(node.name) has no primitive channel \(key)")
                }
                let value = node.param(spec.name)
                let literal = component.map { value.vec4[$0] } ?? value.float
                // A node ID remains stable when the modeller renames the part.
                return try BoundScalar(literal, rule: #"ch("../\#(node.id)/\#(key)")"#)
            }
        }

        package func beveled(_ distance: Float, segments: Int, named name: String) throws -> Part {
            guard distance.isFinite, distance >= 0, segments >= 1 else {
                throw ProcGraph.EditError("A bevel requires a finite nonnegative distance and at least one segment")
            }
            return try then(.polybevel, named: name, params: ["dist": .float(distance), "divs": .int(segments)])
        }

        package func grouped(_ group: String, named name: String) throws -> Part {
            try then(.groupcreate, named: name, params: ["groupname": .string(group)])
        }

        package func material(_ slot: String, named name: String) throws -> Part {
            try then(.attribcreate, named: name, params: ["class": .string("primitive"), "name": .string("material"),
                                                         "type": .string("string"), "string": .string(slot)])
        }

        /// Sets a literal value, replacing any channel expressions on that parameter.
        @discardableResult
        package func set(_ param: String, _ value: ProcParam) throws -> Part {
            let node = try self.node
            let spec = try ProcMeshBuilder.validate(param, value, for: node)
            builder.graph.nodes[index].params[param] = value
            for channel in ProcExprContext.channels(of: spec) {
                builder.graph.nodes[index].expressions[channel] = nil
            }
            return self
        }

        /// Drives a numeric channel with a cook-time expression. An empty source restores its literal.
        @discardableResult
        package func expression(_ channel: String, _ source: String) throws -> Part {
            let node = try self.node
            guard let (spec, component) = ProcExprContext.locate(channel, in: node) else {
                throw ProcGraph.EditError("\(node.name) has no numeric channel \(channel)")
            }
            let key = ProcExprContext.channels(of: spec)[component ?? 0]
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { _ = try ProcExpr.parse(trimmed) }
            builder.graph.nodes[index].expressions[key] = trimmed.isEmpty ? nil : trimmed
            return self
        }
    }

    package typealias PartListBuilder<Element> = EngineCore.PartListBuilder<Element>
    package typealias PartsBuilder = PartListBuilder<Part>

    /// Collects the parts in source order. A failed closure or merge rolls back its edits to this builder.
    package func merge(named name: String, @PartsBuilder _ parts: () throws -> [Part]) throws -> Part {
        try transaction { try merge(parts(), named: name) }
    }

    package func merge(_ parts: [Part], named name: String) throws -> Part {
        try node(.merge, named: name, inputs: parts)
    }

    /// Adds a native node. Input order is significant, for example Boolean takes the workpiece first.
    package func node(_ kind: ProcNodeKind, named name: String, inputs: [Part] = [],
                      params: [String: ProcParam] = [:]) throws -> Part {
        try Self.validateName(name)
        guard graph.named(name) == nil else { throw ProcGraph.EditError("A node is already named \(name)") }
        guard inputs.allSatisfy({ $0.builder === self }) else {
            throw ProcGraph.EditError("\(name) has an input from another builder")
        }
        // An element path can use a node name or its generated ID. Reserve the n1, n2, … names
        // for their own IDs so adding a node never makes an existing path ambiguous.
        if name.first == "n", let number = Int(name.dropFirst()), number > 0, name == "n\(number)",
           name != graph.uniqueID() {
            throw ProcGraph.EditError("\(name) is reserved for a node ID")
        }
        if kind == .output, graph.nodes.contains(where: { $0.kind == .output }) {
            throw ProcGraph.EditError("The network already has an Output node")
        }
        let row = (inputs.map(\.row).max() ?? -1) + 1
        let column = columnsByRow[row, default: 0]
        let at = SIMD2(Float(column) * ProcGraph.columnGap, Float(row) * ProcGraph.rowGap)
        var next = graph
        let index = next.nodes.count
        let id = next.add(kind, at: at, params: params, name: name)
        let node = next.nodes[index]
        for (param, value) in params { _ = try Self.validate(param, value, for: node) }
        for (slot, input) in inputs.enumerated() {
            let source = try input.node
            guard next.link(source.id, to: id, slot) else {
                throw ProcGraph.EditError("Cannot connect \(source.name) to input \(slot + 1) of \(name)")
            }
        }
        graph = next
        columnsByRow[row] = column + 1
        return Part(builder: self, index: index, row: row, handle: newHandle())
    }

    /// Exposes a parameter on the asset interface. Node expressions can read it with ch("../name").
    package func control(_ name: String, value: ProcParam, span: ClosedRange<Float>? = nil) throws {
        try Self.validateName(name)
        guard !graph.interface.contains(where: { $0.name == name }) else {
            throw ProcGraph.EditError("A control is already named \(name)")
        }
        if let span {
            guard span.lowerBound.isFinite && span.upperBound.isFinite else {
                throw ProcGraph.EditError("\(name) requires a finite slider range")
            }
            if case .int = value,
               Int(exactly: span.lowerBound.rounded()) == nil || Int(exactly: span.upperBound.rounded()) == nil {
                throw ProcGraph.EditError("\(name) requires a slider range representable as integers")
            }
        }
        graph.interface.append(PromotedParam(name, value: value, span: span, targets: []))
    }

    /// Binds an integer interface parameter directly to native integer node parameters.
    package func integer(_ name: String, default value: Int, span: ClosedRange<Int>? = nil) throws -> IntegerControl {
        let slider = try span.map { range -> ClosedRange<Float> in
            guard let lower = Float(exactly: range.lowerBound), let upper = Float(exactly: range.upperBound) else {
                throw ProcGraph.EditError("The integer slider endpoints must be representable by the asset interface")
            }
            return lower...upper
        }
        try control(name, value: .int(value), span: slider)
        return IntegerControl(builder: self, index: graph.interface.count - 1)
    }

    package struct IntegerControl {
        private let builder: ProcMeshBuilder
        private let index: Int
        private let handle: Int

        fileprivate init(builder: ProcMeshBuilder, index: Int) {
            self.builder = builder
            self.index = index
            self.handle = builder.newHandle()
        }

        /// Installs a native promotion and its initial literal for direct graph cooks.
        func bind(to part: Part, parameter: String) throws {
            guard part.builder === builder else { throw ProcGraph.EditError("The integer control belongs to another builder") }
            try builder.validateHandle(handle)
            let node = try part.node
            try part.set(parameter, builder.graph.interface[index].value)
            builder.graph.interface[index].targets.append(.init(node: node.name, param: parameter))
        }

        package func set(_ value: Int) throws {
            try builder.validateHandle(handle)
            builder.graph.interface[index].value = .int(value)
            for target in builder.graph.interface[index].targets {
                if let node = builder.graph.named(target.node) {
                    builder.graph.setParam(node.id, target.param, .int(value))
                }
            }
        }
    }

    /// Promotes a scalar parameter and returns its live dimension for use throughout this recipe.
    package func scalar(_ name: String, default value: Float, span: ClosedRange<Float>? = nil) throws -> ScalarControl {
        guard value.isFinite else { throw ProcGraph.EditError("\(name) requires a finite default") }
        try control(name, value: .float(value), span: span)
        return ScalarControl(builder: self, name: name, index: graph.interface.count - 1)
    }

    package final class ScalarControl: Scalar {
        private let builder: ProcMeshBuilder
        private let index: Int
        private let handle: Int

        fileprivate init(builder: ProcMeshBuilder, name: String, index: Int) {
            self.builder = builder
            self.index = index
            let handle = builder.newHandle()
            self.handle = handle
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            super.init { owner in
                guard owner === builder else { throw ProcGraph.EditError("\(name) belongs to another builder") }
                try builder.validateHandle(handle)
                return try BoundScalar(builder.graph.interface[index].value.float, rule: "ch(\"../\(escaped)\")")
            }
        }

        /// Changes the promoted value used by the next graph snapshot.
        package func set(_ value: Float) throws {
            guard value.isFinite else { throw ProcGraph.EditError("A scalar control requires a finite value") }
            try builder.validateHandle(handle)
            builder.graph.interface[index].value = .float(value)
        }
    }

    /// Returns all authored nodes, with the selected part used by both the viewport and asset cooker.
    package func build(output: Part) throws -> ProcGraph {
        guard output.builder === self else { throw ProcGraph.EditError("The output belongs to another builder") }
        let id = try output.node.id
        if let explicit = graph.nodes.first(where: { $0.kind == .output }), explicit.id != id {
            throw ProcGraph.EditError("Select the explicit Output node \(explicit.name) as the output")
        }
        var result = graph
        result.setDisplay(id)
        result.setRender(id)
        return result
    }

    private static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw ProcGraph.EditError("Expected a nonempty node or control name usable as a path component: '\(name)'")
        }
    }

    private static func validate(_ param: String, _ value: ProcParam, for node: ProcNode) throws -> ProcParamSpec {
        guard let spec = node.spec.param(param) else { throw ProcGraph.EditError("\(node.name) has no parameter \(param)") }
        switch (spec.value, value) {
        case (.float, .float), (.int, .int), (.bool, .bool), (.string, .string), (.vec2, .vec2),
             (.vec3, .vec3), (.vec4, .vec4), (.points, .points), (.ramp, .ramp):
            return spec
        default:
            throw ProcGraph.EditError("\(node.name)/\(param) expects a value of the same type as \(spec.value)")
        }
    }
}
