import Foundation
import MLX
import MLXNN
import NeuralPhysics

/// A trained network as `eval` and `finetune` take it: its module, its kind and config, its normaliser.
struct LoadedSurrogate {
    let module: Module
    let network: SurrogateNetwork
    let kind: SurrogateKind
    let configJSON: Data
    let normaliser: Normaliser
    let normaliserJSON: Data
    let step: Int

    /// The weights file `url` (SurrogateFile).
    init(url: URL, step: Int) throws {
        let file = try SurrogateFile.load(url: url)
        switch file.kind {
        case .gnn:
            let c = try JSONDecoder().decode(ContactGNN.Config.self, from: file.configJSON)
            let m = ContactGNN(width: c.width, rounds: c.rounds)
            module = m
            network = m
        case .mlp:
            let m = NeighbourMLP(config: try JSONDecoder().decode(NeighbourMLP.Config.self, from: file.configJSON))
            module = m
            network = m
        }
        try SurrogateFile.apply(file.arrays, to: module)
        eval(module)
        kind = file.kind
        configJSON = file.configJSON
        normaliserJSON = file.normaliserJSON
        normaliser = try JSONDecoder().decode(Normaliser.self, from: file.normaliserJSON)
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
