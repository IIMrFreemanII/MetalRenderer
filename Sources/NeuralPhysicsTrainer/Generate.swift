import Foundation
import NeuralPhysics

/// The command line's `--flag value` pairs and bare arguments.
struct Options {
    var positional: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ arguments: [String], flags known: Set<String> = []) {
        var i = 0
        while i < arguments.count {
            let a = arguments[i]
            if a.hasPrefix("--") {
                let name = String(a.dropFirst(2))
                if known.contains(name) {
                    flags.insert(name)
                } else if i + 1 < arguments.count {
                    values[name] = arguments[i + 1]
                    i += 1
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func root(name: String) -> URL {
        values["root"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? Dataset.defaultRoot(name: name)
    }
}

/// `generate <name> --episodes N [--first-seed S] [--far] [--root DIR]`. One episode at a time: each step already uses
/// every core.
func generate(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: ["far"])
    guard let name = options.positional.first, let episodes = options.values["episodes"].flatMap({ Int($0) }), episodes > 0 else {
        print("usage: generate <name> --episodes N [--first-seed S] [--far] [--root DIR]")
        return 2
    }
    let first = options.values["first-seed"].flatMap { UInt64($0) } ?? 0
    let far = options.flags.contains("far")
    do {
        var dataset = try Dataset.create(root: options.root(name: name))
        guard dataset.index.pileVersion == PileScene.version else {
            print("generate: \(dataset.root.path) holds pileVersion \(dataset.index.pileVersion), this build's is \(PileScene.version)")
            return 1
        }
        var made = 0, skipped = 0, seconds = 0.0, bytes = 0
        let started = Date()
        for seed in first..<(first + UInt64(episodes)) {
            if dataset.contains(seed: seed) {
                skipped += 1
                continue
            }
            let t0 = Date()
            let spec = PileScene.spec(seed: seed, far: far)
            let episode = PileScene.record(spec)
            let took = Date().timeIntervalSince(t0)
            try dataset.write(episode, far: far, seconds: took)
            let path = dataset.root.appendingPathComponent("episodes/\(seed).safetensors").path
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil ?? 0
            bytes += size
            made += 1
            seconds += took
            print(String(format: "seed %llu  %@  bodies %d  %.2f s  %.1f MB", seed, spec.kind.rawValue, episode.bodyCount, took, Double(size) / 1e6))
        }
        print(String(format: "generated %d episodes (%d already there) in %.1f s (%.1f s of stepping), %.1f MB", made, skipped,
                     Date().timeIntervalSince(started), seconds, Double(bytes) / 1e6))
        return 0
    } catch {
        print("generate: \(error)")
        return 1
    }
}
