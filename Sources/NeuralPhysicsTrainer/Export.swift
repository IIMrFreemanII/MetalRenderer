import Foundation
import EngineCore
import NeuralPhysics

/// `export <run> [--step S] [--to PATH] [--runs-root DIR]`: a run's checkpoint (its newest unless `--step`) as the
/// app's network, `Assets/NeuralPhysics/pile.safetensors` (Git LFS; the engine's `NeuralModels.pile`). It is loaded
/// first, so a file that doesn't load isn't exported.
func export(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let runName = options.positional.first else {
        print("usage: export <run> [--step S] [--to PATH] [--runs-root DIR]")
        return 2
    }
    do {
        let folder = RunFolder(name: runName, runsRoot: options.values["runs-root"])
        let loaded = try LoadedSurrogate(run: folder, step: options.values["step"].flatMap { Int($0) })
        let to = options.values["to"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
        try FileManager.default.copyItem(at: folder.weights(loaded.step), to: to)
        print("exported \(runName) step \(loaded.step) (\(loaded.kind.rawValue)) to \(to.path)")
        return 0
    } catch {
        print("export: \(error)")
        return 1
    }
}
