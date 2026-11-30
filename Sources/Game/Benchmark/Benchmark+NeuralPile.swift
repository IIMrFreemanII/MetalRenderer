import EngineCore
import Foundation
import Physics
import MetalRenderer

/// The neural pile (Scene+NeuralPile.swift) at the physics look, stepped by the network (`neuralpile`) or by the solver
/// (`neuralpilereal`), the same seed in both, so the two modes' PNGs compare frame for frame: paused at 1, 3 and 10 s;
/// the far pile at 3 s, and a pile over a heightfield and a ramp (seed 129) at 3 s; a pile with shots and a blast
/// (seed 669, a test seed: two shots at 2.2 s, a blast at 7.1 s) just after each; then the first 10 s moving for timing
/// (the frame's `cpu` column is the steps' time). Each setting prints how many bodies sleep and are awake when it ends, and with the
/// network its steps' time per part.
extension Benchmark {
    static let neuralPileModes: [String: () -> [Config]] = [
        "neuralpile": { neuralPile(.neural) }, "neuralpilereal": { neuralPile(.solver) }, "neuralpilegpu": { neuralPile(.neuralGPU) },
        "neuralpilecost": { neuralPileCost() }, "neuralpilevideo": { neuralPileVideo() }, "neuralpileshowcase": { neuralPileShowcase() },
    ]

    /// The neural pile's video (`recording`; `.claude/skills/offscreen/scripts/video.sh -m neuralpilevideo` writes one mp4
    /// per setting): the first 10 s of a test seed with two shots and a blast (669), stepped by the network, then by the
    /// solver, from the scene's camera. The clock starts at -1 s, so that the warm-up's second ends as the first frame is
    /// recorded (the physics waits until 0).
    static func neuralPileVideo(seed: Int = 669) -> [Config] {
        PhysicsSettings.Stepper.allCases.map { stepper in
            var scene = SceneSettings(kind: .neuralPile)
            scene.physics.stepper = stepper
            scene.physics.pileSeed = seed
            var c = Config(stepper.name, scale: RenderSettings.physicsScale, upscale: 3, gi: nil,
                           scene: scene) { $0.usePhysicsLook() }.frames(601).recording()
            c.startTime = -Float(60) / 60   // Benchmark.warmupFrames x fixedDt
            return c
        }
    }

    /// What the network steps, one recorded shot each (`video.sh -m neuralpileshowcase`, the frames kept to caption and
    /// join them): test seeds it never saw, from the scene's camera. A drop into a bowl, a box and ramps (269), a spill
    /// (29), a stack (259), a heightfield (149), shots and a blast (669), a far pile of 824 bodies with an arch (any
    /// SDF: a box less a cylinder), stepped by the network on the GPU (the scene's default), and seed 269 again stepped
    /// by the solver, to set beside the first.
    static func neuralPileShowcase() -> [Config] {
        let shots: [(name: String, seed: Int, far: Bool, stepper: PhysicsSettings.Stepper, seconds: Int)] = [
            ("1-drop", 269, false, .neuralGPU, 8), ("2-spill", 29, false, .neuralGPU, 8), ("3-stack", 259, false, .neuralGPU, 8),
            ("4-heightfield", 149, false, .neuralGPU, 8), ("5-shots", 669, false, .neuralGPU, 10), ("6-far", 269, true, .neuralGPU, 10),
            ("7-solver", 269, false, .solver, 8),
        ]
        return shots.map { s in
            var scene = SceneSettings(kind: .neuralPile)
            scene.physics.stepper = s.stepper
            scene.physics.pileSeed = s.seed
            scene.physics.pileFar = s.far
            // A clean look, not the scene's fast one (0.375x upscaled 3x, 3 shadow rays: speckled soft shadows and blocky
            // edges): traced at the output's resolution with temporal AA and 8 shadow rays a pixel.
            var c = Config(s.name, scale: 2, upscale: 0, gi: nil, scene: scene) {
                $0.usePhysicsLook()
                $0.renderScale = 2
                $0.upscaleFactor = 0
                $0.taa = true
                $0.megaLights.samples = 8
            }.frames(60 * s.seconds + 1).recording()
            c.startTime = -Float(60) / 60   // (as neuralPileVideo)
            if s.far { c.camera = Scene.camera([0, 4.6, 10.5], pitch: -0.42) }   // (back far enough for the whole pile)
            return c
        }
    }

    static func neuralPile(_ stepper: PhysicsSettings.Stepper) -> [Config] {
        var scene = SceneSettings(kind: .neuralPile)
        scene.physics.stepper = stepper
        let base = Config("", scale: RenderSettings.physicsScale, upscale: 3, gi: nil, scene: scene) { $0.usePhysicsLook() }
        var out: [Config] = [1, 3, 10].map { base.named("\(Int($0)) s").still(at: $0) }
        out.append(base.named("far 3 s").with { $0.scene.physics.pileFar = true }.still(at: 3))
        out.append(base.named("heightfield 3 s").with { $0.scene.physics.pileSeed = 129 }.still(at: 3))   // (and a ramp)
        let events = base.with { $0.scene.physics.pileSeed = 669 }
        out.append(events.named("shots 2.4 s").still(at: 2.4))
        out.append(events.named("blast 7.3 s").still(at: 7.3))
        out.append(events.named("events 10 s").still(at: 10))
        out.append(base.named("moving").frames(600))
        out.append(base.named("far moving").with { $0.scene.physics.pileFar = true }.frames(600))
        return out.map { c in
            var c = c
            c.captureHook = neuralPileReport(c.name, stepper)
            return c
        }
    }

    /// What the neural pile's settings print when they end: how many bodies sleep, and the steppers' own numbers.
    static func neuralPileReport(_ name: String, _ stepper: PhysicsSettings.Stepper) -> (Renderer) -> Void {
        { renderer in
            if let w = renderer.scene.physics {
                // (A world the GPU steps: its bodies and steps are the GPU's, the CPU's copy stays at the start.)
                let gpu = renderer.physicsGPU.flatMap { $0.simulates ? $0 : nil }
                let bodies = gpu?.readBodies() ?? w.bodies, steps = gpu?.stepsEncoded ?? w.stepIndex
                let enabled = bodies.filter { $0.info.y & PhysicsWorld.disabledBit == 0 }
                let asleep = enabled.filter { $0.info.y & PhysicsWorld.asleep != 0 }.count
                print("neural pile (\(name), \(stepper.title)): \(asleep) of \(enabled.count) bodies asleep (\(enabled.count - asleep) awake) at step \(steps)")
            }
            if let g = renderer.scene.neuralGPUStepper {
                print("neural GPU stepper (\(name)): \(g.failures) failed")
            }
            guard let s = renderer.scene.neuralStepper else { return }
            let t = s.timing, n = Double(max(t.steps, 1)) / 1000
            print(String(format: "neural stepper (%@): %d steps, %d bodies, ms per step: features %.2f, network %.2f, integrate %.2f; %d failed",
                         name, t.steps, renderer.scene.physics?.bodies.count ?? 0, t.features / n, t.network / n, t.integrate / n, s.failures))
        }
    }

    /// What ways of stepping a neural pile cost at 182 bodies (seed 269's own pile), 1k, 4k, 16k, 64k and 100k (tiles of
    /// it on a plane, no shots or blasts: `PhysicsSettings.pileBodies`): the network on the CPU, the network on the GPU,
    /// the solver on the CPU and the solver on the GPU (the CPU's two only to 16k: seconds a step beyond). Per size and
    /// way, 240 frames from the start for timing (60 at 64k and 100k) and a still at 3 s for the sleepers line. At 16k
    /// and 100k the GPU's two also time 60 frames from 3 s and from 10 s ("<bodies> <way> from 3 s"), once the pile has
    /// partly settled, to show the cost by how many are awake. The table's `physics` column is the GPU's physics pass
    /// per frame (one step a frame) and `cpu` the frame's CPU (the CPU's steps run on the render thread in a benchmark).
    /// Each setting prints how many bodies are asleep and awake when it ends. "solver gpu" runs no shots or blasts (none
    /// in tiled piles anyway).
    static func neuralPileCost() -> [Config] {
        let ways: [(name: String, stepper: PhysicsSettings.Stepper, backend: PhysicsSettings.Backend?, gpu: Bool)] = [
            ("network cpu", .neural, nil, false), ("network gpu", .neuralGPU, nil, true), ("solver cpu", .solver, nil, false),
            ("solver gpu", .solver, PhysicsSettings.Backend.gpu, true),
        ]
        var out: [Config] = []
        for count in [0, 1024, 4096, 16384, 65536, 100000] {
            let bodies = count == 0 ? 182 : count
            for way in ways where way.gpu || count <= 16384 {
                var scene = SceneSettings(kind: .neuralPile)
                scene.physics.stepper = way.stepper
                scene.physics.pileBodies = count
                if let b = way.backend { scene.physics.backend = b }
                let base = Config("", scale: RenderSettings.physicsScale, upscale: 3, gi: nil, scene: scene) { $0.usePhysicsLook() }
                var configs = [base.named("\(bodies) \(way.name)").frames(count >= 65536 ? 60 : 240),
                               base.named("\(bodies) \(way.name) 3 s").still(at: 3)]
                if way.gpu && (count == 16384 || count == 100000) {
                    for t in [3.0, 10.0] { configs.append(base.named("\(bodies) \(way.name) from \(Int(t)) s").frames(60, from: t)) }
                }
                for var c in configs {
                    c.captureHook = neuralPileReport(c.name, way.stepper)
                    out.append(c)
                }
            }
        }
        return out
    }
}
