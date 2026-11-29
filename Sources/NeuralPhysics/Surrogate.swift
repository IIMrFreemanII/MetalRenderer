import Foundation
import MLX
import MLXNN

/// A trained network as the trainer's `eval` and `finetune` and the app's stepper take it: its module, its kind and
/// config, its normaliser, from a weights file (SurrogateFile).
package struct Surrogate {
    package let module: Module
    package let network: SurrogateNetwork
    package let kind: SurrogateKind
    package let configJSON: Data
    package let normaliser: Normaliser
    package let normaliserJSON: Data

    /// A network as it is (a test's).
    package init<M: Module & SurrogateNetwork>(_ network: M, kind: SurrogateKind, normaliser: Normaliser) {
        module = network
        self.network = network
        self.kind = kind
        configJSON = Data("{}".utf8)
        self.normaliser = normaliser
        normaliserJSON = (try? JSONEncoder().encode(normaliser)) ?? Data()
    }

    package init(url: URL) throws {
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
    }
}
