import EngineCore
import Foundation
import NeuralPhysics
import Physics

/// The learned surrogate's network as the app runs it: `Assets/NeuralPhysics/pile.safetensors` (the trainer's
/// `export`), loaded once, the first time a scene asks for it, and kept: its weights never change, so scenes share them
/// as they share a texture cache. Nil (and why, printed once) if the file is missing or doesn't load.
enum NeuralModels {
    static let pileURL = Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")

    static let pile: Surrogate? = {
        let t0 = Date()
        do {
            let s = try Surrogate(url: pileURL)
            print(String(format: "Neural physics: %@ network from %@ in %.2f s", s.kind.rawValue, pileURL.lastPathComponent, Date().timeIntervalSince(t0)))
            return s
        } catch {
            print("Neural physics: no network (\(pileURL.path): \(error)); the solver steps the bodies")
            return nil
        }
    }()
}

extension Scene {
    /// Steps the scene's bodies with the learned surrogate (NeuralStepper) if the scene may (`learnedBodies`) and the
    /// settings ask for it (`PhysicsSettings.stepper`), after the world is finished (it takes the bodies' constants).
    /// Otherwise the solver steps them, as always; if the network was asked for and can't step this world, it says why.
    /// A world with a stepper is stepped on the CPU (Renderer+Setup's `onGPU`).
    func installBodyStepper() {
        guard settings.kind.definition.learnedBodies, settings.physics.stepper == .neural, let world = physics else { return }
        if let reason = neuralStepperBlocker(world) {
            print("Neural physics: the solver steps this scene's bodies (\(reason))")
            return
        }
        guard let surrogate = NeuralModels.pile else { return }
        var shapes: [PileShape] = []
        shapes.reserveCapacity(world.bodies.count)
        for b in world.bodies {
            let sdf = instances[Int(b.info.z)].sdf
            shapes.append(PileShape(sdf: sdfShapes[sdf])!)   // (neuralStepperBlocker checked them)
        }
        world.use(NeuralStepper(surrogate: surrogate, world: world, constants: BodyConstants.of(shapes: shapes, world)))
    }

    /// Why the network can't step `world`, or nil if it can.
    private func neuralStepperBlocker(_ world: PhysicsWorld) -> String? {
        let blockers = world.stepperBlockers
        if !blockers.isEmpty { return "it has \(blockers.joined(separator: ", "))" }
        if world.bodies.isEmpty { return "no bodies" }
        for b in world.bodies {
            let i = Int(b.info.z)
            guard i >= 0, i < instances.count, instances[i].sdf >= 0 else { return "a body that isn't an SDF shape" }
            if PileShape(sdf: sdfShapes[instances[i].sdf]) == nil { return "a body that isn't a box, sphere or cylinder" }
        }
        return nil
    }

    /// The network stepping the scene's bodies, if one does: its timing and failures (for a benchmark's report).
    package var neuralStepper: NeuralStepper? { physics?.stepper as? NeuralStepper }
}
