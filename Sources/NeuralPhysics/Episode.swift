import Foundation
import simd
import Physics

/// One episode: a seed and the solver's states over its steps. The shapes and statics are rebuilt from the seed
/// (`PileScene.world(PileScene.spec(seed:far:))`); the contacts are found again from a state by the same code the
/// runtime uses.
///
/// Row t is the state at step t's start (after the step's `apply`, before `step()`); row T is the end.
package struct Episode {
    package static let stateWidth = 13
    package static let grabWidth = 8
    package static let kickWidth = 8

    package var seed: UInt64
    /// The `PileScene.version` it was made with.
    package var version: Int
    /// T, the steps.
    package var steps: Int
    /// B, the bodies (the shots' balls too).
    package var bodyCount: Int
    /// [(T+1) x B x 13]: position, rotation xyzw, velocity, angular.
    package var state: [Float]
    /// [(T+1) x B]: `info.y`.
    package var flags: [UInt32]
    /// [(T+1) x 8]: target xyz, held, anchor xyz, body.
    package var grab: [Float]
    /// [K x 8]: what a step's shots and blasts did to a body's velocities at its start (in its row already): step,
    /// body, linear change xyz, angular change xyz, 0. The step velocities found from the poses miss these, so the
    /// features add them back (Features.swift).
    package var kicks: [Float]

    package init(seed: UInt64, version: Int = PileScene.version, steps: Int, bodyCount: Int, state: [Float], flags: [UInt32], grab: [Float],
                 kicks: [Float] = []) {
        self.seed = seed
        self.version = version
        self.steps = steps
        self.bodyCount = bodyCount
        self.state = state
        self.flags = flags
        self.grab = grab
        self.kicks = kicks
    }

    /// The same bits (floats compared by their bits).
    package func sameBits(as other: Episode) -> Bool {
        seed == other.seed && version == other.version && steps == other.steps && bodyCount == other.bodyCount
            && flags == other.flags && state.count == other.state.count && grab.count == other.grab.count
            && zip(state, other.state).allSatisfy { $0.bitPattern == $1.bitPattern }
            && zip(grab, other.grab).allSatisfy { $0.bitPattern == $1.bitPattern }
            && kicks.count == other.kicks.count && zip(kicks, other.kicks).allSatisfy { $0.bitPattern == $1.bitPattern }
    }

    /// Row `t`'s state of body `b`: its 13 floats start here.
    @inline(__always) package func stateIndex(_ t: Int, _ b: Int) -> Int { (t * bodyCount + b) * Episode.stateWidth }
}

extension PileScene {
    /// Runs the spec's world `steps` steps (its commands, then a step, each time) and records the rows.
    package static func record(_ spec: PileSpec, steps: Int = PileScene.episodeSteps) -> Episode {
        let world = PileScene.world(spec)
        let count = world.bodies.count
        var state = [Float](), flags = [UInt32](), grab = [Float](), kicks = [Float]()
        state.reserveCapacity((steps + 1) * count * Episode.stateWidth)
        flags.reserveCapacity((steps + 1) * count)
        grab.reserveCapacity((steps + 1) * Episode.grabWidth)
        func row() {
            for b in world.bodies {
                state += [b.position.x, b.position.y, b.position.z, b.rotation.x, b.rotation.y, b.rotation.z, b.rotation.w,
                          b.velocity.x, b.velocity.y, b.velocity.z, b.angular.x, b.angular.y, b.angular.z]
                flags.append(b.info.y)
            }
            let g = world.grab
            grab += [g.target.x, g.target.y, g.target.z, g.target.w, g.anchor.x, g.anchor.y, g.anchor.z, Float(g.body)]
        }
        for t in 0..<steps {
            let before = spec.events.contains { $0.step == t } ? world.bodies : []
            apply(spec, step: t, to: world)
            for (i, b) in before.enumerated() {
                let a = world.bodies[i]
                let dv = PhysicsMath.xyz(a.velocity) - PhysicsMath.xyz(b.velocity), dw = PhysicsMath.xyz(a.angular) - PhysicsMath.xyz(b.angular)
                guard dv != .zero || dw != .zero else { continue }
                kicks += [Float(t), Float(i), dv.x, dv.y, dv.z, dw.x, dw.y, dw.z]
            }
            row()
            world.step()
        }
        row()
        return Episode(seed: spec.seed, steps: steps, bodyCount: count, state: state, flags: flags, grab: grab, kicks: kicks)
    }
}
