import Foundation
import simd
import NeuralPhysics
import Physics

/// `check <name> [--replays K] [--root DIR]`: K episodes (spread over the dataset) rebuilt from their seeds, their bits
/// compared with the files; then the dataset's stats. Exits 1 on any mismatch.
func check(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let name = options.positional.first else {
        print("usage: check <name> [--replays K] [--root DIR]")
        return 2
    }
    let replays = options.values["replays"].flatMap { Int($0) } ?? 4
    do {
        let dataset = try Dataset.open(root: options.root(name: name))
        let entries = dataset.index.episodes
        guard !entries.isEmpty else {
            print("check: \(dataset.root.path) has no episodes")
            return 1
        }
        var mismatches = 0
        let count = min(replays, entries.count)
        let picks = (0..<count).map { $0 * entries.count / count }
        var asleepShare = 0.0, topSpeed: Float = 0
        for p in picks {
            let entry = entries[p]
            let stored = try dataset.read(seed: entry.seed)
            let again = PileScene.record(PileScene.spec(seed: entry.seed, far: entry.far), steps: entry.steps)
            let same = again.sameBits(as: stored)
            if !same { mismatches += 1 }
            let end = entry.steps * stored.bodyCount
            var enabled = 0, asleep = 0
            for b in 0..<stored.bodyCount {
                let f = stored.flags[end + b]
                if f & PhysicsWorld.disabledBit != 0 { continue }
                enabled += 1
                if f & PhysicsWorld.asleep != 0 { asleep += 1 }
            }
            asleepShare += Double(asleep) / Double(max(enabled, 1))
            var top: Float = 0
            for t in 0...stored.steps {
                for b in 0..<stored.bodyCount {
                    let i = stored.stateIndex(t, b)
                    top = max(top, length(SIMD3(stored.state[i + 7], stored.state[i + 8], stored.state[i + 9])))
                }
            }
            topSpeed = max(topSpeed, top)
            print("seed \(entry.seed)  bodies \(stored.bodyCount)  steps \(stored.steps)  asleep at the end \(asleep)/\(enabled)  top speed \(String(format: "%.1f", top)) m/s  \(same ? "bits match" : "BITS DIFFER")")
        }
        var grabs = 0, shots = 0, blasts = 0, bodies = 0, far = 0
        for e in entries {
            let spec = PileScene.spec(seed: e.seed, far: e.far)
            if spec.grab != nil { grabs += 1 }
            if spec.shotCount > 0 { shots += 1 }
            if spec.blastCount > 0 { blasts += 1 }
            bodies += e.bodies
            if e.far { far += 1 }
        }
        let n = Double(entries.count)
        print(String(format: "%d episodes (%d far): %.0f bodies on average, grab %.0f%%, shot %.0f%%, blast %.0f%%; replayed %d: asleep at the end %.0f%%, top speed %.1f m/s",
                     entries.count, far, Double(bodies) / n, 100 * Double(grabs) / n, 100 * Double(shots) / n, 100 * Double(blasts) / n,
                     picks.count, 100 * asleepShare / Double(max(picks.count, 1)), topSpeed))
        if mismatches > 0 {
            print("check: \(mismatches) of \(picks.count) replays differ from their files")
            return 1
        }
        print("check: \(picks.count) replays match bit for bit")
        return 0
    } catch {
        print("check: \(error)")
        return 1
    }
}
