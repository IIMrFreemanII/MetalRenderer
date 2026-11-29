import EngineCore
import Foundation
import MetalRenderer
import Physics
import simd

/// What a click does in the neural pile (keys 1, 2, 3), as in the destruction scene: grab a body and drag it, shoot a
/// ball from the camera, or set off a blast where the cursor points. The shots and blasts are the world's commands (a
/// replay does them again), in the ranges the network trained on: the training ball at 14 m/s (8 to 20), a blast of
/// 1.5 m and 5 m/s (1 to 2 m, 3 to 8 m/s) over one step.
enum NeuralPileTool: Int, CaseIterable {
    case grab, shoot, blast

    var title: String { ["Grab", "Shoot", "Blast"][rawValue] }
    var help: String { ["drag a body about", "click: a ball from the camera", "click: a blast where you point"][rawValue] }
}

/// The neural pile's keys (Scene+NeuralPile.swift): N switches between the network and the solver (the scene is made
/// again with the other, from its start), 1 2 3 pick the tool, and a box in the top-left corner says which steps the
/// bodies, how long the network's steps take and what a click does. Made with the scene (SceneDefinition.behaviour),
/// on the render thread after.
final class NeuralPilePlayer: SceneBehaviour {
    var captured = false
    var tool = NeuralPileTool.grab
    private var nextShot = 0
    private var lines: [String] = []
    /// The network's step time (ms), smoothed over the frames, and the timing it was last found from.
    private var shownMs: Double = 0
    private var last = (seconds: 0.0, steps: 0)

    static let shotSpeed: Float = 14
    static let blastRadius: Float = 1.5, blastPush: Float = 5

    func keyDown(_ r: Renderer, _ key: String, isRepeat: Bool) -> Bool {
        if key.lowercased() == "n" {
            if !isRepeat {
                let all = PhysicsSettings.Stepper.allCases, now = r.settings.scene.physics.stepper
                r.settings.scene.physics.stepper = all[(all.firstIndex(of: now)! + 1) % all.count]
            }
            return true
        }
        guard let n = Int(key), (1...3).contains(n) else { return false }
        if !isRepeat { tool = NeuralPileTool(rawValue: n - 1)! }
        return true
    }

    /// The tool isn't Grab: a press doesn't take a body (the click fires on release).
    var grabs: Bool { tool == .grab }

    /// A click with Shoot or Blast at `cursor`.
    func click(_ r: Renderer, at cursor: SIMD2<Float>) -> Bool {
        guard tool != .grab else { return false }
        guard r.scene.physics != nil else { return true }
        let direction = r.cursorRayForPainter(cursor), from = r.camera.position
        // (With the steps on their own thread: once those asked for are done, so the command lands on its step.)
        r.scene.withPhysics { physics in fire(physics, from: from, direction: direction) }
        return true
    }

    private func fire(_ physics: PhysicsWorld, from: SIMD3<Float>, direction: SIMD3<Float>) {
        switch tool {
        case .grab:
            return
        case .shoot:
            // The pool's balls in turn: the world's last bodies.
            let pool = Scene.neuralPileShotPool, first = physics.bodies.count - pool
            guard first >= 0 else { return }
            let body = first + nextShot % pool
            nextShot += 1
            physics.command(.shoot, body: body, origin: from + direction * 0.6, direction: direction, magnitude: NeuralPilePlayer.shotSpeed)
        case .blast:
            // On the body under the cursor, or the ground there.
            var point: SIMD3<Float>?
            if let hit = physics.pick(origin: from, direction: direction) {
                point = from + direction * hit.distance
            } else if direction.y < -1e-3 {
                point = from + direction * (-from.y / direction.y)
            }
            guard let point else { return }
            physics.command(.blast, origin: point, radius: NeuralPilePlayer.blastRadius, magnitude: NeuralPilePlayer.blastPush, steps: 1)
        }
    }

    var hud: SceneHUD? { lines.isEmpty ? nil : SceneHUD(lines: lines) }

    func lateUpdate(_ r: Renderer, dt: Float) {
        let p = r.scene.settings.physics
        let pile = "seed \(p.pileSeed)\(p.pileFar ? ", far" : ""), \(r.scene.physics?.bodies.count ?? 0) bodies"
        let keys = NeuralPileTool.allCases.map { "\($0.rawValue + 1) \($0.title)" }.joined(separator: "   ")
        let toolLine = "\(tool.title): \(tool.help)      \(keys)"
        // (The steps' own counters, read while the physics' thread may be writing them: a figure to show, no more.)
        if r.scene.neuralGPUStepper != nil {
            lines = ["The network steps the bodies on the GPU (\(pile))", "N  the network on the CPU instead", toolLine]
            return
        }
        guard let t = r.scene.neuralStepper?.timing else {
            lines = ["The solver steps the bodies (\(pile))", "N  the network on the GPU instead", toolLine]
            return
        }
        let seconds = t.features + t.network + t.integrate
        if t.steps > last.steps {
            let ms = (seconds - last.seconds) * 1000 / Double(t.steps - last.steps)
            shownMs = shownMs == 0 ? ms : shownMs + (ms - shownMs) * 0.05
        }
        last = (seconds, t.steps)
        lines = ["The network steps the bodies: " + String(format: "%.1f ms a step", shownMs) + " (\(pile))", "N  the solver instead", toolLine]
    }
}
