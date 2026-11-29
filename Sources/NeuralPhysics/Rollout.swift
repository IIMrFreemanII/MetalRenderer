import Foundation
import simd
import EngineCore
import Physics
import MLX

/// Pile worlds stepped by a surrogate in place of the solver's substeps, many at once: each world runs its step's
/// start (`PhysicsWorld.beginStep`: the broad and narrow phase, waking), then one network call steps every world's
/// moving bodies, then each world ends its step (`endStep`: who sleeps) and takes its next row's commands
/// (`PileScene.apply`). What the network reads is written by the training batches' writer (`GraphWriter`) from each
/// world's window, its last three rows, so a rollout's graphs are made by the same code as training's.
///
/// Velocities are kept as training finds them (Features.swift): u(t) is the step velocity from row t - 1's pose to
/// row t's plus the row's kicks (what `apply`'s shots and blasts changed), so a body put to sleep, its velocity
/// zeroed, still has the step it last took.
///
/// The evaluation (`eval`) and the rollout fine-tuning (`finetune`) of NeuralPhysicsTrainer use it; the runtime's
/// stepper (M4) steps one world the same way.
package final class Rollout {
    /// One world being stepped.
    package struct Track {
        package var spec: PileSpec
        package let world: PhysicsWorld
        package var constants: [BodyConstants]
        /// The row the world is at: its state at that step's start, after its commands.
        package internal(set) var row: Int
        /// What the writer reads: rows 0, 1, 2 are t - 2, t - 1, t (state and flags only in row 2, u in all three,
        /// targets in row 2), and the step's contacts as step 2's.
        package var window: LoadedEpisode
        /// Between `begin` and `finish`: the step's parameters and poses at its start.
        var pending: (GPUPhysicsParams, [SIMD8<Float>])?
        /// Steps whose network output wasn't finite (the bodies were left where they were).
        package var failures = 0

        package var bodyCount: Int { window.episode.bodyCount }

        /// Body `i`'s pose at the row.
        package func pose(_ i: Int) -> (SIMD3<Float>, SIMD4<Float>) {
            let s = (2 * bodyCount + i) * Episode.stateWidth, x = window.episode.state
            return (SIMD3(x[s], x[s + 1], x[s + 2]), SIMD4(x[s + 3], x[s + 4], x[s + 5], x[s + 6]))
        }

        /// Body `i`'s u(t), ω(t) at the row.
        package func velocity(_ i: Int) -> (SIMD3<Float>, SIMD3<Float>) {
            let o = (2 * bodyCount + i) * 6, u = window.motion.u
            return (SIMD3(u[o], u[o + 1], u[o + 2]), SIMD3(u[o + 3], u[o + 4], u[o + 5]))
        }
    }

    /// Seconds spent, over every step so far.
    package struct Timing {
        /// The worlds' step starts, ends and commands.
        package var physics: Double = 0
        /// Windows, the writer and the arrays.
        package var features: Double = 0
        /// The network, its evaluation and reading its output back.
        package var network: Double = 0
        /// The bodies' new poses.
        package var integrate: Double = 0
        package var steps = 0
        package var graphs = 0
        package init() {}
    }

    package let network: SurrogateNetwork
    package let normaliser: Normaliser
    private let scale: GraphWriter.Scale
    package var tracks: [Track] = []
    package var timing = Timing()

    package init(network: SurrogateNetwork, normaliser: Normaliser) {
        self.network = network
        self.normaliser = normaliser
        scale = GraphWriter.Scale(normaliser)
    }

    /// A world (built from `spec`, `PileScene.world`; any earlier use of it is forgotten) set to row `row` of a
    /// recorded episode, its velocity history the episode's (`motion`). Returns the track's index.
    @discardableResult
    package func add(spec: PileSpec, world: PhysicsWorld, constants: [BodyConstants], episode e: Episode, motion: EpisodeMotion, row: Int) -> Int {
        precondition(row <= e.steps && world.bodies.count == e.bodyCount)
        StepContacts.load(e, row: row, into: world)
        for i in world.bodies.indices {
            // (No still time: the episode doesn't keep it. A body asleep in the row stays so until woken.)
            world.bodies[i].prevPosition = SIMD4(PhysicsMath.xyz(world.bodies[i].position), 0)
            world.bodies[i].prevRotation = world.bodies[i].rotation
        }
        world.broadEpoch = -1   // (the broad and narrow phases' memos: of another state)
        world.narrowEpoch = -1
        world.stepIndex = row
        let B = e.bodyCount
        var u = [Float](repeating: 0, count: 3 * B * 6)
        for k in 0..<3 {
            let source = max(row - 2 + k, 0)
            for j in 0..<(B * 6) { u[k * B * 6 + j] = motion.u[source * B * 6 + j] }
        }
        let window = Episode(seed: e.seed, version: e.version, steps: 3, bodyCount: B,
                             state: [Float](repeating: 0, count: 3 * B * Episode.stateWidth), flags: [UInt32](repeating: 0, count: 3 * B),
                             grab: [Float](repeating: 0, count: 3 * Episode.grabWidth))
        let track = Track(spec: spec, world: world, constants: constants, row: row,
                          window: LoadedEpisode(episode: window, contacts: StepContacts(bodyCount: B),
                                                motion: EpisodeMotion(u: u, targets: [Float](repeating: 0, count: 3 * B * 6)), constants: constants))
        tracks.append(track)
        return tracks.count - 1
    }

    package func removeAll() { tracks.removeAll(keepingCapacity: true) }

    /// One step of these tracks.
    package func step(_ which: [Int]) {
        begin(which)
        let batch = graphs(which)
        finish(which, batch, predict(batch))
    }

    /// The step's start on each world: its contacts and its row into its window.
    package func begin(_ which: [Int]) {
        let t0 = Date()
        for k in which {
            precondition(tracks[k].pending == nil, "begin twice")
            let world = tracks[k].world
            tracks[k].pending = PhysicsPool.shared.run { world.beginStep() }
            let B = tracks[k].bodyCount
            var contacts = StepContacts(steps: 2, bodyCount: B)
            contacts.pairStarts = [0, 0, 0]
            contacts.flags = [UInt32](repeating: 0, count: 2 * B)
            contacts.append(world)
            tracks[k].window.contacts = contacts
            world.bodies.withUnsafeBufferPointer { b in
                tracks[k].window.episode.state.withUnsafeMutableBufferPointer { x in
                    for i in 0..<B {
                        let s = (2 * B + i) * Episode.stateWidth
                        x[s] = b[i].position.x; x[s + 1] = b[i].position.y; x[s + 2] = b[i].position.z
                        x[s + 3] = b[i].rotation.x; x[s + 4] = b[i].rotation.y; x[s + 5] = b[i].rotation.z; x[s + 6] = b[i].rotation.w
                    }
                }
            }
            let g = world.grab, r = 2 * Episode.grabWidth
            tracks[k].window.episode.grab.replaceSubrange(r..<(r + Episode.grabWidth),
                                                          with: [g.target.x, g.target.y, g.target.z, g.target.w, g.anchor.x, g.anchor.y, g.anchor.z, Float(g.body)])
        }
        timing.physics += Date().timeIntervalSince(t0)
    }

    /// Their graphs, scaled for the network, in `which`'s order (graph j is track which[j]); the targets are the
    /// windows' (row 2: `setTargets`), zero unless set.
    package func graphs(_ which: [Int]) -> GraphBatch {
        let t0 = Date()
        let items = which.indices.map { GraphWriter.Item(episode: $0, step: 2, noiseSeed: 0) }
        let batch = GraphWriter.batch(which.map { tracks[$0].window }, items, noise: nil, scale: scale)
        timing.features += Date().timeIntervalSince(t0)
        return batch
    }

    /// A track's targets for its next graph ([B x 6], m/s and rad/s), as training's: the change of step velocity
    /// over the step.
    package func setTargets(_ k: Int, _ targets: [Float]) {
        let B = tracks[k].bodyCount
        precondition(targets.count == B * 6)
        tracks[k].window.motion.targets.replaceSubrange((2 * B * 6)..<(3 * B * 6), with: targets)
    }

    /// What would take track `k`'s bodies from where they are to row `row + 1` of `e` (the episode it follows), as
    /// targets ([B x 6], m/s and rad/s: `setTargets`): the step velocities to there less the track's u(t), ω(t). With
    /// how far each body is from its pose in `e`'s row now (m): the rollout fine-tuning trains a network to step back
    /// to the true motion from where its own steps took the bodies, and leaves out those too far off for that.
    package func correctiveTargets(_ k: Int, toward e: Episode) -> (targets: [Float], drift: [Float]) {
        let track = tracks[k], B = track.bodyCount, t = track.row, dt = PhysicsWorld.stepLength
        precondition(t < e.steps && e.bodyCount == B)
        var targets = [Float](repeating: 0, count: B * 6), drift = [Float](repeating: 0, count: B)
        for i in 0..<B {
            let (x, q) = track.pose(i), (u, w) = track.velocity(i)
            let s = e.stateIndex(t + 1, i), r = e.stateIndex(t, i), y = e.state
            let v1 = stepVelocity(x, SIMD3(y[s], y[s + 1], y[s + 2]), dt)
            let w1 = stepAngular(q, SIMD4(y[s + 3], y[s + 4], y[s + 5], y[s + 6]), dt)
            for c in 0..<3 {
                targets[i * 6 + c] = v1[c] - u[c]
                targets[i * 6 + 3 + c] = w1[c] - w[c]
            }
            drift[i] = length(x - SIMD3(y[r], y[r + 1], y[r + 2]))
        }
        return (targets, drift)
    }

    /// Targets ([B x 6], m/s and rad/s) as a network's output for track `k` (`finish`'s `out`): the angular ones times
    /// the bodies' spin radii.
    package func asOutput(_ k: Int, _ targets: [Float]) -> [Float] {
        var out = targets
        for (i, c) in tracks[k].constants.enumerated() {
            let r = FeatureBuilder.spinRadius(c)
            for j in 3..<6 { out[i * 6 + j] *= r }
        }
        return out
    }

    /// The network's output for a batch: per node the change of step velocity (m/s) and of step angular velocity
    /// times the body's spin radius (m/s), [N x 6].
    package func predict(_ batch: GraphBatch) -> [Float] {
        let t0 = Date()
        let out = normaliser.targets(network(normaliser.tensors(batch)))
        eval(out)
        let values = out.asArray(Float.self)
        timing.network += Date().timeIntervalSince(t0)
        timing.steps += 1
        timing.graphs += batch.nodeStarts.count - 1
        return values
    }

    /// The step's end on each world: its moving bodies stepped by `out` (`predict`'s, for `batch` of `which`), the
    /// world's step ended, its next row's commands applied and its velocities found.
    package func finish(_ which: [Int], _ batch: GraphBatch, _ out: [Float]) {
        let dt = PhysicsWorld.stepLength
        for (j, k) in which.enumerated() {
            let t0 = Date()
            guard let (p, start) = tracks[k].pending else { preconditionFailure("finish before begin") }
            tracks[k].pending = nil
            let world = tracks[k].world, B = tracks[k].bodyCount, base = Int(batch.nodeStarts[j])
            var failed = false
            tracks[k].constants.withUnsafeBufferPointer { constants in
            tracks[k].window.motion.u.withUnsafeBufferPointer { u in
            world.bodies.withUnsafeMutableBufferPointer { bodies in
                for i in 0..<B where batch.moving[base + i] > 0 {
                    let o = (base + i) * 6, h = (2 * B + i) * 6, r = FeatureBuilder.spinRadius(constants[i])
                    let v = SIMD3(u[h], u[h + 1], u[h + 2]) + SIMD3(out[o], out[o + 1], out[o + 2])
                    let w = SIMD3(u[h + 3], u[h + 4], u[h + 5]) + SIMD3(out[o + 3], out[o + 4], out[o + 5]) / r
                    var b = bodies[i]
                    let x = PhysicsMath.xyz(b.position), q = b.rotation
                    let (x1, q1) = integrate(x, q, v, w, dt)
                    guard x1.x.isFinite && x1.y.isFinite && x1.z.isFinite && q1.x.isFinite && q1.y.isFinite && q1.z.isFinite && q1.w.isFinite else {
                        failed = true
                        continue
                    }
                    b.prevPosition = SIMD4(x, b.prevPosition.w)
                    b.prevRotation = q
                    b.position = SIMD4(x1, b.position.w)
                    b.rotation = q1
                    b.velocity = SIMD4(v, b.velocity.w)
                    b.angular = SIMD4(w, b.angular.w)
                    if b.info.y & PhysicsWorld.asleep != 0 {   // (the held body, as the solver's integrate wakes it)
                        b.info.y &= ~PhysicsWorld.asleep
                        b.prevPosition.w = 0
                    }
                    bodies[i] = b
                }
            }
            }
            }
            if failed { tracks[k].failures += 1 }
            let t1 = Date()
            timing.integrate += t1.timeIntervalSince(t0)

            PhysicsPool.shared.run { world.endStep(p, start) }
            let row = tracks[k].row + 1
            tracks[k].row = row
            let spec = tracks[k].spec
            let kicked = spec.events.contains { $0.step == row }
            let before = kicked ? world.bodies : []
            PileScene.apply(spec, step: row, to: world)
            // The row's step velocities: from the last row's poses (the window's row 2) to these, plus the kicks.
            let state = tracks[k].window.episode.state   // (read while the track's u is written)
            tracks[k].window.motion.u.withUnsafeMutableBufferPointer { u in
                for m in 0..<(2 * B * 6) { u[m] = u[m + B * 6] }   // (rows 1, 2 to 0, 1)
                state.withUnsafeBufferPointer { x in
                    world.bodies.withUnsafeBufferPointer { bodies in
                        for i in 0..<B {
                            let s = (2 * B + i) * Episode.stateWidth, b = bodies[i]
                            var v = stepVelocity(SIMD3(x[s], x[s + 1], x[s + 2]), PhysicsMath.xyz(b.position), dt)
                            var w = stepAngular(SIMD4(x[s + 3], x[s + 4], x[s + 5], x[s + 6]), b.rotation, dt)
                            if kicked {
                                v += PhysicsMath.xyz(b.velocity) - PhysicsMath.xyz(before[i].velocity)
                                w += PhysicsMath.xyz(b.angular) - PhysicsMath.xyz(before[i].angular)
                            }
                            let o = (2 * B + i) * 6
                            u[o] = v.x; u[o + 1] = v.y; u[o + 2] = v.z
                            u[o + 3] = w.x; u[o + 4] = w.y; u[o + 5] = w.z
                        }
                    }
                }
            }
            timing.physics += Date().timeIntervalSince(t1)
        }
    }
}
