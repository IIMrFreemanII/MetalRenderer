import Foundation
import MLX
import MLXNN
import NeuralPhysics

/// A run's checkpoint as `eval` and `finetune` take it: the network (NeuralPhysics' `Surrogate`) and its step.
struct LoadedSurrogate {
    var surrogate: Surrogate
    let step: Int

    /// Stepping in the precision `--precision` names (`GNNInference.Precision`; float32 when absent).
    mutating func use(_ options: Options) throws {
        if let p = try precision(options) { surrogate = surrogate.stepping(in: p) }
    }

    var module: Module { surrogate.module }
    var network: SurrogateNetwork { surrogate.network }
    var kind: SurrogateKind { surrogate.kind }
    var contacts: ContactSource { surrogate.contacts }
    var configJSON: Data { surrogate.configJSON }
    var normaliser: Normaliser { surrogate.normaliser }
    var normaliserJSON: Data { surrogate.normaliserJSON }

    /// The weights file `url` (SurrogateFile).
    init(url: URL, step: Int) throws {
        surrogate = try Surrogate(url: url)
        self.step = step
    }

    /// A run's checkpoint at `step` (nil: its newest).
    init(run: RunFolder, step: Int? = nil) throws {
        guard let s = step ?? run.latest() else { throw TrainerFailure("run \(run.name) has no checkpoint") }
        try self.init(url: run.weights(s), step: s)
    }
}

struct TrainerFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// `--precision float32|float16|bfloat16|int8|int4`: the stepper's forward in that precision (nil when absent).
func precision(_ options: Options) throws -> GNNInference.Precision? {
    guard let name = options.values["precision"] else { return nil }
    guard let p = GNNInference.Precision(rawValue: name) else {
        throw TrainerFailure("--precision: one of " + GNNInference.Precision.allCases.map(\.rawValue).joined(separator: ", "))
    }
    return p
}
