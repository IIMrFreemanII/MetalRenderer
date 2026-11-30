import Foundation
import MLX
import MLXNN

/// A trained network as the trainer's `eval` and `finetune` and the app's stepper take it: its module, its kind and
/// config, its normaliser, from a weights file (SurrogateFile).
package struct Surrogate {
    /// The trained module (what training and gradients take).
    package let module: Module
    /// What steps: the module's forward, for the GNN in fewer GPU passes (`GNNInference`, its weights as they were when
    /// this was made).
    package private(set) var network: SurrogateNetwork
    package let kind: SurrogateKind
    package let configJSON: Data
    package let normaliser: Normaliser
    package let normaliserJSON: Data
    /// Where the edges it was trained on come from: what a rollout of it must feed it (`Rollout`).
    package let contacts: ContactSource

    /// A network as it is (a test's).
    package init<M: Module & SurrogateNetwork>(_ network: M, kind: SurrogateKind, normaliser: Normaliser, contacts: ContactSource = .narrow) {
        module = network
        self.network = (network as? ContactGNN).map { GNNInference($0) } ?? network
        self.kind = kind
        self.contacts = contacts
        configJSON = Data("{}".utf8)
        self.normaliser = normaliser
        normaliserJSON = (try? JSONEncoder().encode(normaliser)) ?? Data()
    }

    /// This surrogate stepping with the module's own forward (training's): the cost before `GNNInference`.
    package func steppingTheModule() -> Surrogate {
        var s = self
        if let m = module as? SurrogateNetwork { s.network = m }
        return s
    }

    /// This surrogate stepping in `precision` (`GNNInference`'s; a GNN only, others as they are).
    package func stepping(in precision: GNNInference.Precision) -> Surrogate {
        var s = self
        if let m = module as? ContactGNN { s.network = GNNInference(m, precision: precision) }
        return s
    }

    package init(url: URL) throws {
        let file = try SurrogateFile.load(url: url)
        switch file.kind {
        case .gnn:
            let c = try JSONDecoder().decode(ContactGNN.Config.self, from: file.configJSON)
            let m = ContactGNN(width: c.width, rounds: c.rounds)
            module = m
            network = m   // (GNNInference once the weights are in)
        case .mlp:
            let m = NeighbourMLP(config: try JSONDecoder().decode(NeighbourMLP.Config.self, from: file.configJSON))
            module = m
            network = m
        }
        try SurrogateFile.apply(file.arrays, to: module)
        eval(module)
        if let m = module as? ContactGNN { network = GNNInference(m) }
        kind = file.kind
        contacts = file.contacts
        configJSON = file.configJSON
        normaliserJSON = file.normaliserJSON
        normaliser = try JSONDecoder().decode(Normaliser.self, from: file.normaliserJSON)
    }
}
