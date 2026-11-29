import Foundation
import NeuralPhysics
import Physics

/// `prepare <dataset> [--root DIR] [--split train|val|test]`: each episode without contacts gets them found again
/// (`StepContacts.find`) and written to `contacts/<seed>.safetensors`. One episode at a time: `find` uses the one
/// physics pool.
func prepare(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let name = options.positional.first else {
        print("usage: prepare <dataset> [--root DIR] [--split train|val|test]")
        return 2
    }
    var split: DatasetSplit?
    if let s = options.values["split"] {
        guard let parsed = DatasetSplit(rawValue: s) else {
            print("prepare: --split is train, val or test")
            return 2
        }
        split = parsed
    }
    do {
        let dataset = try Dataset.open(root: options.root(name: name))
        let entries = dataset.index.episodes.filter { split == nil || $0.split == split }
        var made = 0, skipped = 0, bytes = 0
        let started = Date()
        for entry in entries {
            _ = try dataset.constants(seed: entry.seed, far: entry.far)   // (made and kept if missing: ConstantsFile.swift)
            if dataset.hasContacts(seed: entry.seed) {
                skipped += 1
                continue
            }
            let t0 = Date()
            let episode = try dataset.read(seed: entry.seed)
            let contacts = StepContacts.find(PileScene.spec(seed: entry.seed, far: entry.far), episode)
            try dataset.writeContacts(contacts, seed: entry.seed)
            let took = Date().timeIntervalSince(t0)
            let path = dataset.root.appendingPathComponent("contacts/\(entry.seed).safetensors").path
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil ?? 0
            bytes += size
            made += 1
            print(String(format: "seed %llu  bodies %d  steps %d  %.2f s  %.1f MB", entry.seed, episode.bodyCount, episode.steps, took, Double(size) / 1e6))
        }
        print(String(format: "prepared %d episodes (%d already had contacts) in %.1f s, %.1f MB", made, skipped, Date().timeIntervalSince(started), Double(bytes) / 1e6))
        return 0
    } catch {
        print("prepare: \(error)")
        return 1
    }
}
