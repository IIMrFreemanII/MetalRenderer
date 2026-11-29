import Foundation
import NeuralPhysics
import Physics
import simd

/// `stats <dataset> [--root DIR] [--episodes N]`: what the targets look like over the moving bodies of the first N
/// training episodes. Percentiles of |Δv| and |Δω|, for bodies free in the air and bodies touching something, and how
/// much of the squared total the top 1% carries (a few impacts dominating the loss).
func stats(_ arguments: [String]) -> Int32 {
    let options = Options(arguments)
    guard let name = options.positional.first else {
        print("usage: stats <dataset> [--root DIR] [--episodes N]")
        return 2
    }
    let count = options.values["episodes"].flatMap { Int($0) } ?? 20
    do {
        let dataset = try Dataset.open(root: options.root(name: name))
        var free: ([Float], [Float]) = ([], []), touching: ([Float], [Float]) = ([], []), speed: [Float] = []
        var moving = 0, total = 0
        for seed in dataset.seeds(split: .train).prefix(count) where dataset.hasContacts(seed: seed) {
            let episode = try dataset.read(seed: seed), contacts = try dataset.readContacts(seed: seed)
            for t in 0..<episode.steps {
                let f = FrameInput.episode(episode, contacts, step: t)
                let targets = FrameInput.targets(episode, step: t, history: f.history)
                var touches = [Bool](repeating: false, count: f.bodyCount)
                let pairs = Array(f.pairBodies)
                for p in 0..<(pairs.count / 2) {
                    touches[Int(pairs[2 * p])] = true
                    if pairs[2 * p + 1] >= 0 { touches[Int(pairs[2 * p + 1])] = true }
                }
                for i in 0..<f.bodyCount {
                    total += 1
                    guard PhysicsWorld.moves(flags: f.flags[i]) else { continue }
                    moving += 1
                    let dv = SIMD3(targets[i * 6], targets[i * 6 + 1], targets[i * 6 + 2])
                    let dw = SIMD3(targets[i * 6 + 3], targets[i * 6 + 4], targets[i * 6 + 5])
                    if touches[i] {
                        touching.0.append(simd_length(dv)); touching.1.append(simd_length(dw))
                    } else {
                        free.0.append(simd_length(dv)); free.1.append(simd_length(dw))
                    }
                    let h = i * FrameInput.historyWidth
                    speed.append(simd_length(SIMD3(f.history[h], f.history[h + 1], f.history[h + 2])))
                }
            }
        }
        func line(_ label: String, _ xs: [Float]) {
            guard !xs.isEmpty else { return print("\(label): none") }
            let s = xs.sorted()
            func p(_ q: Double) -> Float { s[min(Int(Double(s.count - 1) * q), s.count - 1)] }
            let squares = s.map { Double($0 * $0) }, all = squares.reduce(0, +)
            let top = squares.suffix(max(s.count / 100, 1)).reduce(0, +)
            print(String(format: "%@  n %d  p50 %.4f  p90 %.4f  p99 %.4f  p99.9 %.4f  max %.3f  top 1%% of squares %.0f%%",
                         label, s.count, p(0.5), p(0.9), p(0.99), p(0.999), s.last!, 100 * top / max(all, 1e-12)))
        }
        print("moving \(moving) of \(total) body-steps")
        line("free      |dv| m/s  ", free.0)
        line("free      |dw| rad/s", free.1)
        line("touching  |dv| m/s  ", touching.0)
        line("touching  |dw| rad/s", touching.1)
        line("speed     |u|  m/s  ", speed)
        return 0
    } catch {
        print("stats: \(error)")
        return 1
    }
}
