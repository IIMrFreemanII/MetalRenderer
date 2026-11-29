import EngineCore
import Foundation
import MetalRenderer
import Physics

/// The neural pile's keys (Scene+NeuralPile.swift): N switches between the network and the solver (the scene is made
/// again with the other, from its start), and a box in the top-left corner says which steps the bodies and how long
/// the network's steps take. Made with the scene (SceneDefinition.behaviour), on the render thread after.
final class NeuralPilePlayer: SceneBehaviour {
    var captured = false
    private var lines: [String] = []
    /// The network's step time (ms), smoothed over the frames, and the timing it was last found from.
    private var shownMs: Double = 0
    private var last = (seconds: 0.0, steps: 0)

    func keyDown(_ r: Renderer, _ key: String, isRepeat: Bool) -> Bool {
        guard key.lowercased() == "n" else { return false }
        if !isRepeat {
            r.settings.scene.physics.stepper = r.settings.scene.physics.stepper == .neural ? .solver : .neural
        }
        return true
    }

    var hud: SceneHUD? { lines.isEmpty ? nil : SceneHUD(lines: lines) }

    func lateUpdate(_ r: Renderer, dt: Float) {
        let p = r.scene.settings.physics
        let pile = "seed \(p.pileSeed)\(p.pileFar ? ", far" : ""), \(r.scene.physics?.bodies.count ?? 0) bodies"
        // (The steps' own counters, read while the physics' thread may be writing them: a figure to show, no more.)
        guard let t = r.scene.neuralStepper?.timing else {
            lines = ["The solver steps the bodies (\(pile))", "N  the network instead"]
            return
        }
        let seconds = t.features + t.network + t.integrate
        if t.steps > last.steps {
            let ms = (seconds - last.seconds) * 1000 / Double(t.steps - last.steps)
            shownMs = shownMs == 0 ? ms : shownMs + (ms - shownMs) * 0.05
        }
        last = (seconds, t.steps)
        lines = ["The network steps the bodies: " + String(format: "%.1f ms a step", shownMs) + " (\(pile))", "N  the solver instead"]
    }
}
