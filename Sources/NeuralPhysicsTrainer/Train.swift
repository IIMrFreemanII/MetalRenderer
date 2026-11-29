import Foundation
import MLX
import MLXNN
import MLXOptimizers
import NeuralPhysics

nonisolated(unsafe) private var stopRequested: Int32 = 0

/// `train <run> --data <dataset> --model gnn|mlp [flags]`: one-step training on the GPU, GNS-style velocity noise, Adam
/// with a cosine rate, gradient norm clipped to 1. `--steps` is the total: with `--from`, the step count goes on from the
/// run it starts from (its network's kind and size, its normaliser, its optimiser) up to it.
func train(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["overfit"])
    guard let runName = options.positional.first else {
        print("usage: train <run> --data <dataset> --model gnn|mlp [--steps N] [--graphs N] [--lr R] [--lr-end R] [--noise-linear V] [--noise-angular V]")
        print("             [--width W] [--rounds R] [--edge-width W] [--layers L] [--val-every N] [--checkpoint-every N] [--seed S]")
        print("             [--contacts narrow|probe] [--root DIR] [--runs-root DIR] [--from RUN]")
        return 2
    }
    func number<T: LosslessStringConvertible>(_ key: String, _ fallback: T) -> T { options.values[key].flatMap { T($0) } ?? fallback }
    var config = TrainConfig()
    config.from = options.values["from"]
    config.runsRoot = options.values["runs-root"]
    var source: RunFolder?
    if let from = config.from {
        source = RunFolder(name: from, runsRoot: config.runsRoot)
        guard let previous = try? source!.readConfig() else {
            print("train: no run \(from) in \(source!.url.deletingLastPathComponent().path)")
            return 1
        }
        config = previous
        config.from = from
        config.runsRoot = options.values["runs-root"]
    }
    var requested: ContactSource?
    if let c = options.values["contacts"] {
        guard let parsed = ContactSource(rawValue: c) else {
            print("train: --contacts is narrow or probe")
            return 2
        }
        requested = parsed
    }
    if let requested, source != nil, requested != config.source {
        print("train: --contacts \(requested.rawValue) differs from run \(config.from ?? "")'s (\(config.source.rawValue)): --from keeps the run's contacts")
        return 2
    }
    config.contacts = requested ?? config.source
    if let data = options.values["data"] { config.data = data }
    if let root = options.values["root"] { config.root = root }
    if let m = options.values["model"] {
        guard source == nil, let kind = SurrogateKind(rawValue: m) else {
            print(source == nil ? "train: --model is gnn or mlp" : "train: --from keeps the run's model")
            return 2
        }
        config.model = kind
    } else if source == nil {
        print("train: --model gnn|mlp is needed")
        return 2
    }
    guard !config.data.isEmpty else {
        print("train: --data <dataset> is needed")
        return 2
    }
    config.steps = number("steps", config.steps)
    config.graphs = number("graphs", config.graphs)
    config.lr = number("lr", config.lr)
    config.lrEnd = number("lr-end", config.lrEnd)
    config.noiseLinear = number("noise-linear", config.noiseLinear)
    config.noiseAngular = number("noise-angular", config.noiseAngular)
    config.valEvery = number("val-every", config.valEvery)
    config.checkpointEvery = number("checkpoint-every", config.checkpointEvery)
    config.seed = number("seed", config.seed)
    config.huber = number("huber", config.huber)
    if source == nil {
        if config.model == .mlp { config.width = 256 }
        config.width = number("width", config.width)
        config.rounds = number("rounds", config.rounds)
        config.edgeWidth = number("edge-width", config.edgeWidth)
        config.layers = number("layers", config.layers)
    }
    do {
        let folder = RunFolder(name: runName, runsRoot: config.runsRoot)
        switch config.model {
        case .gnn:
            return try trainRun(ContactGNN(width: config.width, rounds: config.rounds), try JSONEncoder().encode(ContactGNN.Config(width: config.width, rounds: config.rounds)),
                                config, folder, source, options)
        case .mlp:
            let c = NeighbourMLP.Config(edgeWidth: config.edgeWidth, width: config.width, layers: config.layers)
            return try trainRun(NeighbourMLP(config: c), try JSONEncoder().encode(c), config, folder, source, options)
        }
    } catch {
        print("train: \(error)")
        return 1
    }
}

private func trainRun<M: Module & SurrogateNetwork>(_ model: M, _ networkConfig: Data, _ config: TrainConfig, _ folder: RunFolder,
                                                   _ source: RunFolder?, _ options: Options) throws -> Int32 {
    let dataset = try Dataset.open(root: URL(fileURLWithPath: ((config.root ?? Dataset.defaultRoot(name: config.data).path) as NSString).expandingTildeInPath))
    let contacts = config.source
    for entry in dataset.index.episodes where !dataset.hasContacts(seed: entry.seed, source: contacts) {
        print("train: seed \(entry.seed) has no \(contacts.rawValue) contacts: run prepare \(config.data) --contacts \(contacts.rawValue) first")
        return 1
    }
    try folder.create()
    try folder.write(config)
    // Every batch has its own node and edge counts, so MLX's cache of freed buffers (kept by size) grew without end:
    // 26 and 38 GB after 400 steps of two runs on a 48 GB Mac. Capped, it reuses what it can and frees the rest.
    Memory.cacheLimit = 1 << 30
    eval(model)

    let noise = config.noiseLinear > 0 || config.noiseAngular > 0 ? FeatureBuilder.Noise(linear: config.noiseLinear, angular: config.noiseAngular) : nil
    var start = 0
    var normaliser = Normaliser.identity
    let optimizer = Adam(learningRate: config.lr)
    if let source {
        guard let step = source.latest() else {
            print("train: run \(source.name) has no checkpoint")
            return 1
        }
        let file = try SurrogateFile.load(url: source.weights(step))
        try SurrogateFile.apply(file.arrays, to: model)
        normaliser = try JSONDecoder().decode(Normaliser.self, from: file.normaliserJSON)
        let state = try loadArrays(url: source.optimizer(step))
        optimizer.update(parameters: ModuleParameters.unflattened(state))
        eval(model, optimizer)
        start = step
        print("starting from \(source.name) at step \(step)")
    }
    let loader = BatchLoader(dataset: dataset, split: .train, graphsPerBatch: config.graphs, noise: noise, seed: config.seed &+ UInt64(start),
                             contacts: contacts)
    guard loader.stepCount > 0 else {
        print("train: the training split is empty")
        return 1
    }
    if source == nil {
        let t0 = Date()
        normaliser = try loader.fitNormaliser(graphs: 256)
        print(String(format: "normaliser fitted over 256 graphs in %.1f s", Date().timeIntervalSince(t0)))
    }
    try folder.write(normaliser)
    loader.normaliser = normaliser   // (its batches come out scaled: GraphWriter)
    let normaliserJSON = try JSONEncoder().encode(normaliser)

    // Validation: 8 fixed batches, no noise.
    let validation = BatchLoader(dataset: dataset, split: .val, graphsPerBatch: config.graphs, noise: nil, seed: 12345, contacts: contacts)
    validation.normaliser = normaliser
    var validationBatches: [GraphTensors] = []
    if validation.stepCount > 0 {
        for _ in 0..<8 { validationBatches.append(normaliser.tensors(try validation.next())) }
    }
    validation.stop()

    let lossAndGrad = valueAndGrad(model: model) { (m: M, x: [MLXArray]) -> [MLXArray] in
        let g = tensors(x)
        return [trainingLoss(m(g), g, huber: config.huber)]
    }

    func validate(_ step: Int) {
        guard !validationBatches.isEmpty else { return }
        var loss: Float = 0, sumV: Float = 0, sumW: Float = 0, count: Float = 0
        for g in validationBatches {
            let out = model(g)
            let diff = (normaliser.targets(out) - normaliser.targets(g.targets)) * g.moving
            let sq = diff * diff
            let v = sq[0..., 0..<3].sum(), w = sq[0..., 3..<6].sum(), n = g.moving.sum()
            let l = maskedLoss(out, g)
            eval(l, v, w, n)
            loss += l.item(Float.self)
            sumV += v.item(Float.self)
            sumW += w.item(Float.self)
            count += n.item(Float.self)
        }
        let rmseV = (sumV / max(count * 3, 1)).squareRoot(), rmseW = (sumW / max(count * 3, 1)).squareRoot()
        let valLoss = loss / Float(validationBatches.count)
        // (dw is the change of the surface's speed, ω times the body's radius: FeatureBuilder.spinRadius.)
        print(String(format: "step %d  val loss %.5f  rmse dv %.4f m/s  rmse dw·r %.4f m/s", step, valLoss, rmseV, rmseW))
        folder.appendLog(["step": step, "valLoss": valLoss, "rmseDv": rmseV, "rmseDw": rmseW])
    }

    func checkpoint(_ step: Int) {
        do {
            try folder.saveCheckpoint(step: step, model: model, kind: config.model, networkConfig: networkConfig, normaliser: normaliserJSON, contacts: contacts, optimizer: optimizer.state())
        } catch {
            print("train: checkpoint at step \(step) failed: \(error)")
        }
    }

    signal(SIGINT) { _ in stopRequested = 1 }
    signal(SIGTERM) { _ in stopRequested = 1 }
    print("run \(folder.name): \(config.model.rawValue), \(contacts.rawValue) contacts, \(loader.stepCount) training steps over \(dataset.seeds(split: .train).count) episodes, steps \(start) to \(config.steps)")

    var step = start
    var windowLoss: Float = 0, windowCount = 0
    var windowStart = Date()
    var lastValidated = -1
    // `--overfit`: the same first batch every step, a check that the network can learn it at all (the loss should
    // fall towards 0; if it doesn't, the inputs don't hold what the targets need).
    let overfit = options.flags.contains("overfit") ? normaliser.tensors(try loader.next()) : nil
    while step < config.steps && stopRequested == 0 {
        let lr = config.lrEnd + 0.5 * (config.lr - config.lrEnd) * (1 + cos(Float.pi * Float(step) / Float(max(config.steps, 1))))
        let g = try overfit ?? normaliser.tensors(loader.next())
        let (values, gradients) = lossAndGrad(model, arrays(g))
        let (clipped, _) = clipGradNorm(gradients: gradients, maxNorm: 1)
        optimizer.learningRate = lr
        optimizer.update(model: model, gradients: clipped)
        eval(model, optimizer, values[0])
        windowLoss += values[0].item(Float.self)
        windowCount += 1
        step += 1
        if step % 50 == 0 || step == config.steps {
            let seconds = Date().timeIntervalSince(windowStart)
            let loss = windowLoss / Float(windowCount)
            let ms = seconds * 1000 / Double(windowCount), rate = Double(windowCount * config.graphs) / seconds
            let active = Double(Memory.activeMemory) / 1e9, cached = Double(Memory.cacheMemory) / 1e9
            print(String(format: "step %d  loss %.5f  lr %.2e  %.0f graphs/s  %.1f ms/step  mlx %.1f GB + %.1f GB cached", step, loss, lr, rate, ms,
                         active, cached))
            folder.appendLog(["step": step, "loss": loss, "lr": lr, "graphsPerSecond": rate, "msPerStep": ms, "activeGB": active, "cachedGB": cached])
            if active + cached > 12 { print(String(format: "warning: mlx memory %.1f GB", active + cached)) }
            windowLoss = 0
            windowCount = 0
            windowStart = Date()
        }
        if config.valEvery > 0 && step % config.valEvery == 0 {
            validate(step)
            lastValidated = step
            windowStart = Date()
        }
        if config.checkpointEvery > 0 && step % config.checkpointEvery == 0 { checkpoint(step) }
    }
    loader.stop()
    if lastValidated != step { validate(step) }
    checkpoint(step)
    print(stopRequested != 0 ? "stopped at step \(step), checkpoint written" : "done at step \(step), checkpoint written")
    return 0
}

/// The batch's tensors as an array, for `valueAndGrad` (its closure takes arrays).
private func arrays(_ g: GraphTensors) -> [MLXArray] {
    [g.nodes, g.edges, g.senders, g.receivers, g.neighbours, g.neighbourMask, g.moving, g.targets, g.incoming!]
}

private func tensors(_ x: [MLXArray]) -> GraphTensors {
    GraphTensors(nodes: x[0], edges: x[1], senders: x[2], receivers: x[3], neighbours: x[4], neighbourMask: x[5], moving: x[6], targets: x[7],
                 nodeCount: x[0].shape[0], edgeCount: x[1].shape[0] - 1, incoming: x[8])
}

/// The loss trained on: `maskedLoss`, or with `huber` > 0 the Huber loss of that width (in normalised units), so
/// that the rare violent steps (the top 1% of the targets carry most of their squares) don't swamp the rest.
private func trainingLoss(_ out: MLXArray, _ g: GraphTensors, huber delta: Float) -> MLXArray {
    guard delta > 0 else { return maskedLoss(out, g) }
    let a = abs(out - g.targets)
    let h = MLX.where(a .< delta, 0.5 * a * a, delta * (a - 0.5 * delta))
    return (g.moving * h).sum() / maximum(g.moving.sum() * Float(FeatureLayout.target), 1)
}

/// sum(moving * (out - targets)^2) / max(sum(moving) * 6, 1).
private func maskedLoss(_ out: MLXArray, _ g: GraphTensors) -> MLXArray {
    let d = out - g.targets
    return (g.moving * d * d).sum() / maximum(g.moving.sum() * Float(FeatureLayout.target), 1)
}
