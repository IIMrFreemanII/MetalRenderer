import EngineCore
import Foundation
import Physics
import MetalRenderer

/// The neural pile (Scene+NeuralPile.swift) at the physics look, stepped by the network (`neuralpile`) or by the solver
/// (`neuralpilereal`), the same seed in both, so the two modes' PNGs compare frame for frame: paused at 1, 3 and 10 s;
/// the far pile at 3 s, and a pile over a heightfield and a ramp (seed 129) at 3 s; then the first 10 s moving for timing (the frame's `cpu` column is the steps' time). Each
/// setting with the network prints its steps' time per part when it ends.
extension Benchmark {
    static let neuralPileModes: [String: () -> [Config]] = [
        "neuralpile": { neuralPile(.neural) }, "neuralpilereal": { neuralPile(.solver) },
    ]

    static func neuralPile(_ stepper: PhysicsSettings.Stepper) -> [Config] {
        var scene = SceneSettings(kind: .neuralPile)
        scene.physics.stepper = stepper
        let base = Config("", scale: RenderSettings.physicsScale, upscale: 3, gi: nil, scene: scene) { $0.usePhysicsLook() }
        var out: [Config] = [1, 3, 10].map { base.named("\(Int($0)) s").still(at: $0) }
        out.append(base.named("far 3 s").with { $0.scene.physics.pileFar = true }.still(at: 3))
        out.append(base.named("heightfield 3 s").with { $0.scene.physics.pileSeed = 129 }.still(at: 3))   // (and a ramp)
        out.append(base.named("moving").frames(600))
        out.append(base.named("far moving").with { $0.scene.physics.pileFar = true }.frames(600))
        return out.map { c in
            var c = c
            c.captureHook = { renderer in
                guard let s = renderer.scene.neuralStepper else { return }
                let t = s.timing, n = Double(max(t.steps, 1)) / 1000
                print(String(format: "neural stepper (%@): %d steps, %d bodies, ms per step: features %.2f, network %.2f, integrate %.2f; %d failed",
                             c.name, t.steps, renderer.scene.physics?.bodies.count ?? 0, t.features / n, t.network / n, t.integrate / n, s.failures))
            }
            return c
        }
    }
}
