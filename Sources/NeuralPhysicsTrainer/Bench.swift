import Foundation
import NeuralPhysics

/// `bench-loader <dataset> [--root DIR] [--batches N] [--graphs G] [--noise]`: how fast the training data path is.
/// Batches from the loader (after its pool is loaded), and the batches made into the networks' tensors, each in ms.
func benchLoader(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["noise", "raw"])
    guard let name = options.positional.first else {
        print("usage: bench-loader <dataset> [--root DIR] [--batches N] [--graphs G] [--noise]")
        return 2
    }
    let batches = options.values["batches"].flatMap { Int($0) } ?? 50
    let graphs = options.values["graphs"].flatMap { Int($0) } ?? 16
    do {
        let dataset = try Dataset.open(root: options.root(name: name))
        let noise = options.flags.contains("noise") ? FeatureBuilder.Noise(linear: 0.003, angular: 0.03) : nil
        // One episode's loading, piece by piece.
        if let seed = dataset.seeds(split: .train).first {
            var t = Date()
            func lap(_ what: String) { print(String(format: "  %@ %.1f ms", what, Date().timeIntervalSince(t) * 1000)); t = Date() }
            let e = try dataset.read(seed: seed); lap("read episode")
            let c = try dataset.readContacts(seed: seed); lap("read contacts")
            _ = EpisodeMotion(e); lap("motion")
            let spec = PileScene.spec(seed: seed, far: false); lap("spec")
            let w = PileScene.world(spec); lap("world")
            _ = BodyConstants.of(spec, w); lap("constants")
            let items = (0..<graphs).map { GraphWriter.Item(episode: 0, step: $0 * 30, noiseSeed: UInt64($0)) }
            let l = LoadedEpisode(episode: e, contacts: c, constants: BodyConstants.of(spec, w))
            t = Date()
            for _ in 0..<10 { _ = GraphWriter.batch([l], items, noise: noise, scale: nil) }
            print(String(format: "  write %d graphs of %d bodies: %.2f ms", graphs, e.bodyCount, Date().timeIntervalSince(t) * 100))
        }
        let loader = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: graphs, noise: noise, seed: 7)
        let n = try loader.fitNormaliser(graphs: 64)
        if !options.flags.contains("raw") { loader.normaliser = n }
        var t0 = Date()
        var nodes = 0, edges = 0
        let first = try loader.next()   // (the pool's loading, then the first batch)
        print(String(format: "first batch (the pool loading): %.0f ms", Date().timeIntervalSince(t0) * 1000))
        _ = first
        var made: [GraphBatch] = []
        t0 = Date()
        for _ in 0..<batches {
            let b = try loader.next()
            nodes += b.nodeCount
            edges += b.edgeCount
            made.append(b)
        }
        let perBatch = Date().timeIntervalSince(t0) * 1000 / Double(batches)
        loader.stop()
        t0 = Date()
        for b in made { _ = n.tensors(b) }
        let perTensors = Date().timeIntervalSince(t0) * 1000 / Double(batches)
        print(String(format: "batches of %d graphs: %.1f ms each (%d nodes, %d edges on average); tensors %.1f ms each",
                     graphs, perBatch, nodes / batches, edges / batches, perTensors))
        return 0
    } catch {
        print("bench-loader: \(error)")
        return 1
    }
}
