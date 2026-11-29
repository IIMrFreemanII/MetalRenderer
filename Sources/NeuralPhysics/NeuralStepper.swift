import Foundation
import simd
import EngineCore
import Physics
import MLX

/// The learned surrogate as a world's stepper (Physics' `RigidBodyStepper`): the app's runtime. The world runs its
/// step's start as ever (`beginStep`: the broad and narrow phase, waking), then calls `step`, which moves the bodies
/// that move with one network call, then the world ends its step (`settle`: who sleeps).
///
/// It steps the world as `Rollout` steps a track, with the track's own parts in the same order: the velocities from
/// the last step's start to now (`advance`), the step's contacts and poses (`capture`), the graph (`GraphWriter`, as
/// training writes it), the network, the new poses (`move`). So a world stepping itself with it gives the bits a
/// rollout gives (NeuralStepperTests).
///
/// Not yet (M5): the world's commands (a shot's or a blast's kick into the velocities), which a stepper's world
/// doesn't run yet.
package final class NeuralStepper: RigidBodyStepper {
    package let surrogate: Surrogate
    private let scale: GraphWriter.Scale
    private let constants: [BodyConstants]
    private var track: Rollout.Track
    /// Whether a step ran since the world's start: the first starts from the bodies' own velocities.
    private var started = false
    /// Seconds spent, over every step since the stepper was made (not reset with the world).
    package private(set) var timing = Rollout.Timing()
    /// Steps whose network output wasn't finite for some body (left where it was).
    package var failures: Int { track.failures }

    /// For `world` (finished), body i of constants `constants[i]` (`BodyConstants.of`).
    package init(surrogate: Surrogate, world: PhysicsWorld, constants: [BodyConstants]) {
        self.surrogate = surrogate
        scale = GraphWriter.Scale(surrogate.normaliser)
        self.constants = constants
        track = Rollout.Track(world: world, constants: constants)
    }

    package func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams) {
        precondition(world === track.world, "a stepper steps the world it was made for")
        let t0 = Date()
        if started { track.advance(kicks: nil) }
        started = true
        track.capture()
        let batch = GraphWriter.batch([track.window], [GraphWriter.Item(episode: 0, step: 2, noiseSeed: 0)], noise: nil, scale: scale)
        let t1 = Date()
        let out = Rollout.predict(surrogate.network, surrogate.normaliser, batch)
        let t2 = Date()
        let ok = out.withUnsafeBufferPointer { out in
            batch.moving.withUnsafeBufferPointer { moving in track.move(out, base: 0, moving: moving) }
        }
        if !ok { track.failures += 1 }
        let t3 = Date()
        timing.features += t1.timeIntervalSince(t0)
        timing.network += t2.timeIntervalSince(t1)
        timing.integrate += t3.timeIntervalSince(t2)
        timing.steps += 1
        timing.graphs += 1
    }

    package func reset(_ world: PhysicsWorld) {
        let failures = track.failures
        track = Rollout.Track(world: world, constants: constants)
        track.failures = failures
        started = false
    }
}
