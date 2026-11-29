import EngineCore
import Metal
import simd

/// What moves the bodies through a step in place of the solver's substeps: a learned surrogate (NeuralPhysics'
/// stepper), or the solver itself (`SolverStepper`, the check that the hook changes nothing). The physics module knows
/// no network: a stepper is all it sees.
///
/// The CPU step (PhysicsCPU.swift) runs as ever up to the substeps: the step's commands (shots, blasts: they change
/// the bodies' velocities, which a stepper then reads), the broad phase, waking, `listMoving` and the step's narrow
/// phase. Then `step` runs instead of the colouring and the substeps, and the step ends as ever: `settle` (who sleeps),
/// then the step's count. Only the CPU steps a world with a stepper; the GPU (PhysicsGPU) refuses one.
package protocol RigidBodyStepper: AnyObject {
    /// One step (`PhysicsWorld.stepLength`) of every body in `world.movingBodies` that moves (`PhysicsWorld.moves`, and
    /// the held one, `world.grab`, woken): reads the bodies, this step's pairs and contacts (`pairs`, `pairCounts`,
    /// `contacts`), the grab and gravity (`p.gravity`); writes those bodies' `position`, `rotation`, `velocity`,
    /// `angular`, and their `prevPosition` / `prevRotation` as the solver leaves them (the pose at the step's last
    /// substep's start; `prevPosition.w` is the body's still time, which only `settle` and waking change). It runs
    /// inside `PhysicsPool.shared.run`, so it may use the pool's `parallel`.
    func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams)
    /// The world went back to its start (`PhysicsWorld.reset`): forget whatever was kept from the steps (a history of
    /// velocities), so that a replay gives the same steps.
    func reset(_ world: PhysicsWorld)
    /// The step's commands (shots, blasts, wakes: `PhysicsWorld.command`) are about to change the bodies' velocities,
    /// at the step's start, before `step`: what the bodies were before them, for a stepper that keeps its own history
    /// of velocities (the kicks are the change). Called only in steps with live commands. Nothing, by default.
    func commandsWillRun(_ world: PhysicsWorld)
}

extension RigidBodyStepper {
    package func commandsWillRun(_ world: PhysicsWorld) {}
}

/// A rigid-body stepper the GPU path (PhysicsGPU.encodeSteps) runs in place of its substeps, for a world it steps on
/// the GPU (the neural GPU stepper, in the engine). A step of such a world is: the step's commands
/// (`physicsCommandKernel`: shots, blasts, wakes, with no fractured objects), the broad phase and the links, who wakes
/// (`physicsWakeKernel`, as the CPU's `beginStep` leaves the flags), the narrow phase, each body's pose at the step's
/// start into `start`, then `encodeStep`, then the solver's settle (who sleeps). Everything in the frame's command
/// buffer: no CPU waits.
package protocol GPURigidBodyStepper: AnyObject {
    /// The step's commands are about to change the bodies' velocities (`commandsWillRun`'s twin): encoded only on
    /// steps where one is live, before the command kernel.
    func encodeCommandsWillRun(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers)
    /// One step of every body that moves (and the held one, `b.grab`, woken): reads the bodies, this step's pairs and
    /// contacts, `start`, the grab and the params; writes the moving bodies' `position`, `rotation`, `velocity`,
    /// `angular`, `prevPosition.xyz` and `prevRotation` as the solver leaves them (`RigidBodyStepper.step`). `wake` is
    /// 0 for every body and must stay so (the settle uses it).
    func encodeStep(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers)
    /// The world went back to its start (`PhysicsGPU.encodeReset`, after the bodies'): forget the steps' history.
    func encodeReset(_ enc: ComputePass, pipelines: Pipelines, _ b: PhysicsGPU.StepBuffers)
}

/// The solver's substeps as a stepper: a world with it steps exactly as one without (StepperTests checks the bits).
package final class SolverStepper: RigidBodyStepper {
    package init() {}
    package func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams) { world.solveSubsteps(p) }
    package func reset(_ world: PhysicsWorld) {}
}

extension PhysicsWorld {
    /// What a stepper can't step: the systems the solver's substeps move along with the bodies (their particles,
    /// cloth, soft bodies, joints, hair...), each by name; empty if a stepper may take the world. `use(_:)` refuses
    /// a stepper otherwise.
    package var stepperBlockers: [String] {
        var out: [String] = []
        if !particles.isEmpty { out.append("particles") }
        if !cloths.isEmpty || !unsortedConstraints.isEmpty { out.append("cloth") }
        if !joints.isEmpty || !ragdolls.isEmpty { out.append("joints") }
        if !unsortedTets.isEmpty || !softVertices.isEmpty { out.append("soft bodies") }
        if !hairVertices.isEmpty { out.append("hair") }
        if !muscles.isEmpty || !pins.isEmpty || !skinAttachments.isEmpty { out.append("flesh") }
        if kinematicRows > 0 { out.append("kinematic bodies") }
        if fractures { out.append("fractured objects") }
        if hasCars { out.append("cars") }
        if fluid != nil { out.append("liquids") }
        return out
    }

    /// Steps the bodies on the GPU with `stepper` from now on (nil: the solver again), for PhysicsGPU. Fails as `use`
    /// does, and for a world with a CPU stepper. The CPU's own steps (a CPU backend) don't see it: the solver steps.
    package func useOnGPU(_ stepper: GPURigidBodyStepper?) {
        if stepper != nil {
            let blockers = stepperBlockers
            precondition(blockers.isEmpty, "A stepper can't step a world with \(blockers.joined(separator: ", "))")
            precondition(self.stepper == nil, "A world with a CPU stepper")
        }
        gpuStepper = stepper
    }

    /// Steps the bodies with `stepper` from now on (nil: the solver again). Fails, saying why, for a world a stepper
    /// can't take (`stepperBlockers`).
    package func use(_ stepper: RigidBodyStepper?) {
        if stepper != nil {
            let blockers = stepperBlockers
            precondition(blockers.isEmpty, "A stepper can't step a world with \(blockers.joined(separator: ", "))")
            precondition(gpuStepper == nil, "A world with a GPU stepper")
        }
        self.stepper = stepper
    }
}
