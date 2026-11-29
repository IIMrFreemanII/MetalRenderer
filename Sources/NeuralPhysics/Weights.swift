import Foundation
import MLX
import MLXNN

/// Which network a weights file holds.
package enum SurrogateKind: String, Codable {
    case gnn, mlp
}

/// A surrogate's `.safetensors`: the parameters, and as metadata the kind, the network's config and the normaliser (both
/// JSON text), where its edges come from (`contacts`: "narrow" when absent) and the file format (1).
package struct SurrogateFile {
    package static let format = 1

    package enum Failure: Error, CustomStringConvertible {
        case missingMetadata(String)
        case badFormat(String)
        case missingKey(String)
        case unexpectedKey(String)
        case shapeMismatch(key: String, expected: [Int], found: [Int])

        package var description: String {
            switch self {
            case .missingMetadata(let k): "weights file: no metadata \"\(k)\""
            case .badFormat(let v): "weights file: format \(v), expected \(SurrogateFile.format)"
            case .missingKey(let k): "weights: no array for parameter \(k)"
            case .unexpectedKey(let k): "weights: array \(k) matches no parameter"
            case .shapeMismatch(let k, let e, let f): "weights: \(k) has shape \(f), expected \(e)"
            }
        }
    }

    package static func save(_ network: Module, kind: SurrogateKind, config: Data, normaliser: Data, contacts: ContactSource = .narrow,
                                to url: URL) throws {
        var arrays: [String: MLXArray] = [:]
        for (key, value) in network.parameters().flattened() { arrays[key] = value }
        let metadata = ["kind": kind.rawValue,
                        "config": String(decoding: config, as: UTF8.self),
                        "normaliser": String(decoding: normaliser, as: UTF8.self),
                        "format": String(format),
                        "contacts": contacts.rawValue]
        try MLX.save(arrays: arrays, metadata: metadata, url: url)
    }

    package static func load(url: URL) throws -> (kind: SurrogateKind, configJSON: Data, normaliserJSON: Data, contacts: ContactSource,
                                                 arrays: [String: MLXArray]) {
        let (arrays, metadata) = try loadArraysAndMetadata(url: url)
        func field(_ key: String) throws -> String {
            guard let v = metadata[key] else { throw Failure.missingMetadata(key) }
            return v
        }
        let version = try field("format")
        guard version == String(format) else { throw Failure.badFormat(version) }
        let kindName = try field("kind")
        guard let kind = SurrogateKind(rawValue: kindName) else { throw Failure.badFormat("kind \(kindName)") }
        // (A file without the key is every file made before the probe: the narrow phase's.)
        var contacts = ContactSource.narrow
        if let name = metadata["contacts"] {
            guard let c = ContactSource(rawValue: name) else { throw Failure.badFormat("contacts \(name)") }
            contacts = c
        }
        return (kind, Data(try field("config").utf8), Data(try field("normaliser").utf8), contacts, arrays)
    }

    /// Sets the module's parameters from the arrays; every parameter must have its array, of its shape, and every
    /// array a parameter.
    package static func apply(_ arrays: [String: MLXArray], to module: Module) throws {
        var expected: [String: [Int]] = [:]
        for (key, value) in module.parameters().flattened() { expected[key] = value.shape }
        for key in expected.keys.sorted() {
            guard let found = arrays[key] else { throw Failure.missingKey(key) }
            if found.shape != expected[key]! { throw Failure.shapeMismatch(key: key, expected: expected[key]!, found: found.shape) }
        }
        for key in arrays.keys.sorted() where expected[key] == nil { throw Failure.unexpectedKey(key) }
        module.update(parameters: ModuleParameters.unflattened(arrays))
    }
}
