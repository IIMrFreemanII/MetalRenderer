import EngineCore
import Foundation
import NeuralPhysics
import Physics

/// The learned surrogate's network as the app runs it: `Assets/NeuralPhysics/pile.safetensors` (the trainer's
/// `export`), loaded once, the first time a scene asks for it, and kept: its weights never change, so scenes share them
/// as they share a texture cache. Nil (and why, printed once) if the file is missing or doesn't load.
enum NeuralModels {
    static let pileURL = Assets.directory.appendingPathComponent("NeuralPhysics/pile.safetensors")
    /// What the app steps in: float16 is as accurate as float32 by every measure the trainer has (`eval`, the rest test,
    /// `explosions`) and makes a step 1.2 to 1.4 times faster from 4k bodies up (README, "Precision"). The trainer's
    /// tools default to float32 (`--precision float16` for the app's).
    static let precision = GNNInference.Precision.float16

    static let pile: Surrogate? = {
        let t0 = Date()
        do {
            let s = try Surrogate(url: pileURL).stepping(in: precision)
            print(String(format: "Neural physics: %@ network from %@ (%@) in %.2f s", s.kind.rawValue, pileURL.lastPathComponent,
                         precision.rawValue, Date().timeIntervalSince(t0)))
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
    /// A world with a CPU stepper is stepped on the CPU (Renderer+Setup's `onGPU`). The solver steps such a scene as a
    /// stepper too (`SolverStepper`: the same steps as none), so that its shots and blasts, commands a world without
    /// fractured objects runs only with a stepper, are the same with either. The network on the GPU (`.neuralGPU`, the
    /// default): the scene leaves the renderer a factory (`gpuBodyStepper`) for NeuralGPUStepper, which needs its device,
    /// and the renderer takes the world from the CPU's stepper and gives it to the GPU; the CPU's network stays on the
    /// world until then, so a world stepped without a renderer (a test, a script) is the network's on the CPU.
    func installBodyStepper() {
        gpuBodyStepper = nil
        guard settings.kind.definition.learnedBodies, let world = physics else { return }
        // (The solver with the backend set to the GPU: the GPU's solver, no stepper. A world without fractured objects
        // runs no commands on the GPU then: the seed's shots and blasts don't happen.)
        let solver = { if world.stepperBlockers.isEmpty && self.settings.physics.backend != .gpu { world.use(SolverStepper()) } }
        guard settings.physics.stepper.learned else { return solver() }
        if let reason = neuralStepperBlocker(world) {
            print("Neural physics: the solver steps this scene's bodies (\(reason))")
            return solver()
        }
        guard let surrogate = NeuralModels.pile else { return solver() }
        var shapes: [PileShape] = []
        shapes.reserveCapacity(world.bodies.count)
        for b in world.bodies {
            let sdf = instances[Int(b.info.z)].sdf
            shapes.append(PileShape(sdf: sdfShapes[sdf])!)   // (neuralStepperBlocker checked them)
        }
        let constants = BodyConstants.of(shapes: shapes, world)
        world.use(NeuralStepper(surrogate: surrogate, world: world, constants: constants))
        guard settings.physics.stepper == .neuralGPU else { return }
        guard let module = surrogate.module as? ContactGNN, module.config.width == 128, surrogate.contacts == .narrow else {
            print("Neural physics: the GPU steps only a 128-wide contact GNN on the narrow phase's contacts; the network steps on the CPU")
            return
        }
        // (float32: the module's own weights, not the CPU stepper's float16 copy.)
        let pack = GNNWeightPack(module, normaliser: surrogate.normaliser), normaliser = surrogate.normaliser, substeps = world.substeps
        gpuBodyStepper = { device in
            try NeuralGPUStepper(device: device, normaliser: normaliser, constants: constants, weights: pack, substeps: substeps)
        }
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

    /// The network stepping the scene's bodies on the CPU, if one does: its timing and failures (for a benchmark's report).
    package var neuralStepper: NeuralStepper? { physics?.stepper as? NeuralStepper }
    /// The network stepping them on the GPU, if one does.
    package var neuralGPUStepper: NeuralGPUStepper? { physics?.gpuStepper as? NeuralGPUStepper }
}
