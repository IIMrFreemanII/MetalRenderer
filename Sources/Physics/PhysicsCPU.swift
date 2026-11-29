import EngineCore
import Foundation
import simd
import CPhysicsAtomics

/// The CPU's step: the reference the GPU's (Shaders/Physics.metal) is checked against, and the backend for scenes with
/// few bodies, where a GPU dispatch costs more than the work. Each stage is what a kernel does, over every body, in
/// the same order. Contacts are solved a colour at a time (Gauss-Seidel): no two pairs of a colour share a body, so
/// the GPU solves a colour's pairs at once and gets the same numbers. So are the joints, after the contacts.
extension PhysicsWorld {
    /// A step (1/60 s), its stages on PhysicsPool's workers.
    package func step() {
        PhysicsPool.shared.run { stepStages() }
    }



    private func stepStages() {
        let (p, start) = beginStep()
        if let stepper { stepper.step(self, p) } else { solveSubsteps(p) }   // (a learned one: PhysicsStepper.swift)
        endStep(p, start)
    }

    /// A step's stages after the substeps (or a stepper's step): who sleeps, then the step's count. A learned
    /// stepper that steps many worlds with one network call (NeuralPhysics' Rollout.swift) runs `beginStep`, its
    /// step, then this, on each world. On the pool's workers: inside `PhysicsPool.shared.run`.
    package func endStep(_ p: GPUPhysicsParams, _ start: [SIMD8<Float>]) {
        if hasCars { endCarStep() }
        settle(p, start)
        stepHair(start)
        if fractures { endFractureStep() }     // what broke, what came free, what faded
        if fractures && hasCars { carsGiveWay() }   // a car through what gave way (Physics+Cars.swift)
        stepIndex += 1
    }

    /// A step's stages before the substeps: its commands, the broad phase, who wakes, the links, the moving list and
    /// the step's contacts. Returns the step's parameters and every body's pose at its start, for `settle`.
    /// It changes no pose, so a learned stepper's features can be found by calling it on a recorded state
    /// (NeuralPhysics' Contacts.swift). On the pool's workers: inside `PhysicsPool.shared.run`.
    package func beginStep() -> (GPUPhysicsParams, [SIMD8<Float>]) {
        _ = shapeData   // (made here, if the shapes changed: the stages read it from every core)
        let p = params
        // The shots, blasts, cars' input of this step (a stepper's world: its shots, blasts and wakes, PhysicsStepper.swift).
        if fractures { beginFractureStep() } else if hasCars || stepper != nil { runCommands(UInt32(stepIndex)) }
        broadPhase(p)
        wake(p)
        link()
        particleBroadPhase(p)
        if hasCars { carBroadPhase(p) }   // (before the moving bodies are listed: it wakes the cars' wheels)
        // The liquids before each group of substeps (PhysicsFluidCPU.swift), against the bodies where they are, and
        // what they push the bodies by, before the group's contacts.
        stepFluids()
        listMoving()
        let start = bodies.map { SIMD8<Float>(lowHalf: $0.position, highHalf: $0.rotation) }
        narrowPhase(p, refresh: false)
        return (p, start)
    }

    /// The solver: the step's pairs coloured, then `substeps` substeps of everything the world has (the bodies'
    /// contacts and joints, the particles, cloth, soft bodies, flesh and cars). `SolverStepper` runs it as a stepper.
    package func solveSubsteps(_ p: GPUPhysicsParams) {
        colourPairs()
        for sub in 0..<substeps {
            // The contacts again where the substeps have taken the bodies: found once a step, a turning body's
            // contacts stay where it was (a rolling rim's sinks into the floor, and the push out of it launches it).
            if sub > 0 && sub % PhysicsWorld.contactRefresh == 0 {
                stepFluids()
                listMoving()
                narrowPhase(p, refresh: true)
            }
            if hasCars { carForces(p, sub: sub) }   // the cars' drivetrains and tyres, before their wheels move (Physics+Cars.swift)
            integrate(p, sub: sub)
            integrateParticles(p)
            solveFlesh(p)       // the muscles, and the flesh held to its bones where this substep moved them
            solveCloth(p)
            solveTets(p)
            solveSkin(p)
            solveParticles(p)   // against the bodies where this substep moved them, before they are pushed apart
            if hasCars {
                solveCars(p, sub: sub)
                applyCarReactions()
            }
            solvePositions(p)
            solveVelocities(p)
        }
    }
}

