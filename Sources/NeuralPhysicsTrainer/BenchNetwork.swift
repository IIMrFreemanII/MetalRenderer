import Foundation
import EngineCore
import MLX
import NeuralPhysics
import Physics

/// `bench-network [--counts 256,1024,...] [--runs N] [--at STEP] [--weights PATH]`: the GNN's forward alone, on tiles of
/// seed 39's pile STEP solver steps in (default 60), ms a call (medians of N):
/// * the module's forward (training's), `GNNInference`'s (the stepper's) in each precision, again and again on
///   that step's graph, with each one's largest difference from the module's output;
/// * the stepper's call (`Rollout.predict`: tensors, network, targets read back) on each step's own graph with a solver
///   step between calls, as in a run (the GPU idles while the CPU steps, and the graphs' sizes change).
func benchNetwork(_ arguments: [String]) -> Int32 {
    let options = Options(arguments, flags: [])
    let counts = options.values["counts"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? [256, 1024, 4096, 16384]
    let runs = options.values["runs"].flatMap { Int($0) } ?? 30
    let at = options.values["at"].flatMap { Int($0) } ?? 60
    let url = options.values["weights"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
    func median(_ x: [Double]) -> Double { x.sorted()[x.count / 2] }
    do {
        Memory.cacheLimit = 1 << 30
        let surrogate = try Surrogate(url: url)
        guard let gnn = surrogate.module as? ContactGNN else { print("bench-network: not a GNN"); return 1 }
        let variants: [(String, SurrogateNetwork)] = [
            ("module", gnn),
        ] + GNNInference.Precision.allCases.map { p in
            let n = GNNInference(gnn, precision: p)
            return (String(format: "%@ %.2f MB", p.rawValue, Double(n.weightBytes) / 1e6), n)
        }
        let base = PileScene.spec(seed: 39, far: false)
        for count in counts {
            let spec = PileScene.tiled(base, count: count)
            func graph(_ track: Rollout.Track) -> GraphBatch {
                GraphWriter.batch([track.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil,
                                  scale: GraphWriter.Scale(surrogate.normaliser))
            }
            let world = PileScene.world(spec)
            PhysicsPool.shared.run { for _ in 0..<at { world.step() } }
            var track = Rollout.Track(world: world, constants: BodyConstants.of(spec, world))
            track.capture()
            let g = surrogate.normaliser.tensors(graph(track))
            print(String(format: "%d bodies, %d edges (%.1f a body), incoming lists %d wide", g.nodeCount, g.edgeCount,
                         Double(g.edgeCount) / Double(max(g.nodeCount, 1)), g.incoming.map { $0.dim(1) } ?? 0))
            var reference: MLXArray?
            for (name, net) in variants {
                var times: [Double] = []
                var out = net(g)
                eval(out)
                for i in 0..<(runs + 3) {
                    let t0 = Date()
                    out = net(g)
                    eval(out)
                    if i >= 3 { times.append(Date().timeIntervalSince(t0) * 1000) }
                }
                let diff: Float
                if let reference { diff = abs(out - reference).max().item(Float.self) } else { diff = 0; reference = out }
                print(String(format: "  %-20@ %7.2f ms (min %.2f)  max |diff| %.2e", name, median(times), times.min() ?? 0, diff))
            }
            for (name, net) in variants.prefix(2) {
                var times: [Double] = []
                let w = PileScene.world(spec)
                PhysicsPool.shared.run {
                    for _ in 0..<at { w.step() }
                    var tr = Rollout.Track(world: w, constants: BodyConstants.of(spec, w))
                    for i in 0..<(runs + 3) {
                        w.step()
                        tr.capture()
                        let b = graph(tr)
                        let t0 = Date()
                        _ = Rollout.predict(net, surrogate.normaliser, b)
                        if i >= 3 { times.append(Date().timeIntervalSince(t0) * 1000) }
                    }
                }
                print(String(format: "  %@ between solver steps: %.2f ms (min %.2f)", name, median(times), times.min() ?? 0))
            }
        }
        return 0
    } catch {
        print("bench-network: \(error)")
        return 1
    }
}
