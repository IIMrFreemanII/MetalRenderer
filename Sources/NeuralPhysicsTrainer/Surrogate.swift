import Foundation
import MLX
import MLXNN
import NeuralPhysics

/// A run's checkpoint as `eval` and `finetune` take it: the network (NeuralPhysics' `Surrogate`) and its step.
struct LoadedSurrogate {
    let surrogate: Surrogate
    let step: Int

    var module: Module { surrogate.module }
    var network: SurrogateNetwork { surrogate.network }
    var kind: SurrogateKind { surrogate.kind }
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
