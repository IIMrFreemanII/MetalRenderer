import Foundation
import MLX
import MLXNN
import MLXOptimizers
import NeuralPhysics

/// What a training run is told to do: kept in its folder, so that a resume goes on the same.
struct TrainConfig: Codable {
    var data = ""
    var model = SurrogateKind.gnn
    var steps = 20_000
    var graphs = 16
    var lr: Float = 1e-4
    var lrEnd: Float = 1e-6
    var noiseLinear: Float = 0.003
    var noiseAngular: Float = 0.03
    var width = 128
    var rounds = 8
    var edgeWidth = 64
    var layers = 3
    var valEvery = 500
    var checkpointEvery = 2000
    var seed: UInt64 = 1
    /// The Huber loss's width in normalised units (0: mean squared error).
    var huber: Float = 1
    var root: String? = nil
    var runsRoot: String? = nil
    var from: String? = nil
    /// Where the network's edges come from (`narrow` when the key is absent: every run before the probe). Optional so
    /// that an older config.json still decodes; `source` is what to read.
    var contacts: ContactSource? = nil
    var source: ContactSource { contacts ?? .narrow }
}

/// A run's folder:
///
///     config.json                            what it was told to do
///     log.jsonl                              a line per log, appended
///     normaliser.json
///     checkpoints/<step>.safetensors         the network (SurrogateFile)
///     checkpoints/<step>-optimizer.safetensors   Adam's state
///     latest.txt                             the newest checkpoint's step
struct RunFolder {
    let url: URL
    let name: String

    static func defaultRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MetalRendererNeuralPhysics/runs")
    }

    init(name: String, runsRoot: String?) {
        self.name = name
        let base = runsRoot.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? RunFolder.defaultRoot()
        url = base.appendingPathComponent(name)
    }

    var checkpoints: URL { url.appendingPathComponent("checkpoints") }
    var configURL: URL { url.appendingPathComponent("config.json") }
    var logURL: URL { url.appendingPathComponent("log.jsonl") }
    var normaliserURL: URL { url.appendingPathComponent("normaliser.json") }
    var latestURL: URL { url.appendingPathComponent("latest.txt") }
    func weights(_ step: Int) -> URL { checkpoints.appendingPathComponent("\(step).safetensors") }
    func optimizer(_ step: Int) -> URL { checkpoints.appendingPathComponent("\(step)-optimizer.safetensors") }

    func create() throws {
        try FileManager.default.createDirectory(at: checkpoints, withIntermediateDirectories: true)
    }

    func readConfig() throws -> TrainConfig {
        try JSONDecoder().decode(TrainConfig.self, from: Data(contentsOf: configURL))
    }

    func write(_ config: TrainConfig) throws {
        try pretty(config).write(to: configURL, options: .atomic)
    }

    func write(_ normaliser: Normaliser) throws {
        try pretty(normaliser).write(to: normaliserURL, options: .atomic)
    }

    private func pretty<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    func appendLog(_ fields: [String: Any]) {
        guard let line = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line + Data("\n".utf8))
        try? handle.close()
    }

    /// The newest checkpoint's step, if there is one.
    func latest() -> Int? {
        (try? String(contentsOf: latestURL, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// The network and the optimiser at `step`, then `latest.txt`.
    func saveCheckpoint<M: Module>(step: Int, model: M, kind: SurrogateKind, networkConfig: Data, normaliser: Data, contacts: ContactSource,
                                     optimizer state: ModuleParameters) throws {
        try SurrogateFile.save(model, kind: kind, config: networkConfig, normaliser: normaliser, contacts: contacts, to: weights(step))
        var arrays: [String: MLXArray] = [:]
        for (key, value) in state.flattened() { arrays[key] = value }
        try MLX.save(arrays: arrays, url: optimizer(step))
        try "\(step)\n".write(to: latestURL, atomically: true, encoding: .utf8)
    }
}
