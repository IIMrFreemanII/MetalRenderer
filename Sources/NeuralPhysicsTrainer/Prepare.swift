import Foundation
import NeuralPhysics
import Physics

/// `prepare <dataset> [--root DIR] [--split train|val|test] [--contacts narrow|probe]`: each episode without contacts gets
/// them found again (`StepContacts.find`, or `ContactProbe.find` for probe) and written to `contacts/<seed>.safetensors`
/// (`contacts-probe/` for probe). One episode at a time: `find` uses the one
/// physics pool.
func prepare(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let name = options.positional.first else {
        print("usage: prepare <dataset> [--root DIR] [--split train|val|test] [--contacts narrow|probe]")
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
    var source = ContactSource.narrow
    if let c = options.values["contacts"] {
        guard let parsed = ContactSource(rawValue: c) else {
            print("prepare: --contacts is narrow or probe")
            return 2
        }
        source = parsed
    }
    do {
        let dataset = try Dataset.open(root: options.root(name: name))
        let entries = dataset.index.episodes.filter { split == nil || $0.split == split }
        var made = 0, skipped = 0, bytes = 0
        let started = Date()
        for entry in entries {
            _ = try dataset.constants(seed: entry.seed, far: entry.far)   // (made and kept if missing: ConstantsFile.swift)
            if dataset.hasContacts(seed: entry.seed, source: source) {
                skipped += 1
                continue
            }
            let t0 = Date()
            let episode = try dataset.read(seed: entry.seed)
            let spec = PileScene.spec(seed: entry.seed, far: entry.far)
            let contacts = source == .probe ? ContactProbe.find(spec, episode) : StepContacts.find(spec, episode)
            try dataset.writeContacts(contacts, seed: entry.seed, source: source)
            let took = Date().timeIntervalSince(t0)
            let path = dataset.root.appendingPathComponent("\(source == .narrow ? "contacts" : "contacts-" + source.rawValue)/\(entry.seed).safetensors").path
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil ?? 0
            bytes += size
            made += 1
            print(String(format: "seed %llu  bodies %d  steps %d  %.2f s  %.1f MB", entry.seed, episode.bodyCount, episode.steps, took, Double(size) / 1e6))
        }
        print(String(format: "prepared %d episodes (%d already had %@ contacts) in %.1f s, %.1f MB", made, skipped, source.rawValue, Date().timeIntervalSince(started), Double(bytes) / 1e6))
        return 0
    } catch {
        print("prepare: \(error)")
        return 1
    }
}
