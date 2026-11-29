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
/// The evaluation (`eval`) and the rollout fine-tuning (`finetune`) of NeuralPhysicsTrainer use it; the app's stepper
/// (`NeuralStepper`) steps one live world with a track's parts (`capture`, `move`, `advance`) in the same order.
package final class Rollout {
    /// One world being stepped.
    package struct Track {
        /// The pile it follows (its commands, row by row); nil for a live world (the app's: `NeuralStepper`).
        package var spec: PileSpec?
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
        /// Whether the held body is pulled to the grab's target after the network's step (`Rollout.hold`): always, but
        /// for a replay of recorded steps (RolloutTests: exact targets need nothing more).
        package var pullsGrab = true
        /// Where the step's edges come from (`capture`): the network's.
        package let contacts: ContactSource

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

        /// A world as it is, at its row 0: its velocity history its bodies' own velocities, in all three rows (as
        /// `EpisodeMotion`'s row 0, the solver's).
        package init(world: PhysicsWorld, constants: [BodyConstants], contacts: ContactSource = .narrow) {
            let B = world.bodies.count
            precondition(constants.count == B)
            var u = [Float](repeating: 0, count: 3 * B * 6)
            for i in 0..<B {
                let v = world.bodies[i].velocity, w = world.bodies[i].angular
                for k in 0..<3 {
                    let o = (k * B + i) * 6
                    u[o] = v.x; u[o + 1] = v.y; u[o + 2] = v.z
                    u[o + 3] = w.x; u[o + 4] = w.y; u[o + 5] = w.z
                }
            }
            self.init(spec: nil, world: world, constants: constants, row: 0, u: u, contacts: contacts)
        }

        /// A track whose window's velocity rows are `u` ([3 x B x 6]).
        init(spec: PileSpec?, world: PhysicsWorld, constants: [BodyConstants], row: Int, u: [Float], contacts: ContactSource) {
            let B = world.bodies.count
            let window = Episode(seed: spec?.seed ?? 0, version: PileScene.version, steps: 3, bodyCount: B,
                                 state: [Float](repeating: 0, count: 3 * B * Episode.stateWidth), flags: [UInt32](repeating: 0, count: 3 * B),
                                 grab: [Float](repeating: 0, count: 3 * Episode.grabWidth))
            self.spec = spec
            self.contacts = contacts
            self.world = world
            self.constants = constants
            self.row = row
            self.window = LoadedEpisode(episode: window, contacts: StepContacts(bodyCount: B),
                                        motion: EpisodeMotion(u: u, targets: [Float](repeating: 0, count: 3 * B * 6)), constants: constants)
        }

        /// The step's start, after the world's `beginStep`: its contacts, poses and grab into the window (as step 2).
        package mutating func capture() {
            let B = bodyCount, world = world
            // (The window's contacts kept and refilled: no arrays made a step.)
            window.contacts.steps = 2
            window.contacts.pairStarts.removeAll(keepingCapacity: true)
            window.contacts.pairStarts.append(contentsOf: repeatElement(0, count: 3))
            window.contacts.pairBodies.removeAll(keepingCapacity: true)
            window.contacts.pairData.removeAll(keepingCapacity: true)
            window.contacts.flags.removeAll(keepingCapacity: true)
            window.contacts.flags.append(contentsOf: repeatElement(0, count: 2 * B))
            switch contacts {
            case .narrow: window.contacts.append(world)
            case .probe: ContactProbe.append(world, to: &window.contacts)
            }
            let stateWidth = Episode.stateWidth
            world.bodies.withUnsafeBufferPointer { b in
                window.episode.state.withUnsafeMutableBufferPointer { x in Rollout.writePoses(b, into: x, row: 2, stateWidth: stateWidth) }
            }
            let g = world.grab, r = 2 * Episode.grabWidth
            window.episode.grab.withUnsafeMutableBufferPointer { x in
                x[r] = g.target.x; x[r + 1] = g.target.y; x[r + 2] = g.target.z; x[r + 3] = g.target.w
                x[r + 4] = g.anchor.x; x[r + 5] = g.anchor.y; x[r + 6] = g.anchor.z; x[r + 7] = Float(g.body)
            }
        }

        /// The moving bodies (`moving[base + i] > 0`) stepped by a network's output for them (`out` from node `base`:
        /// per body the change of step velocity and of step angular velocity times its spin radius). False if an
        /// output wasn't finite (that body stays where it was).
        package mutating func move(_ out: UnsafeBufferPointer<Float>, base: Int, moving: UnsafeBufferPointer<Float>) -> Bool {
            let dt = PhysicsWorld.stepLength, asleep = PhysicsWorld.asleep, world = world
            let ok = constants.withUnsafeBufferPointer { constants in
                window.motion.u.withUnsafeBufferPointer { u in
                    world.bodies.withUnsafeMutableBufferPointer { bodies in
                        Rollout.moveBodies(bodies, constants, u, out, base: base, moving: moving, dt: dt, asleep: asleep)
                    }
                }
            }
            let g = world.grab
            if pullsGrab, g.target.w > 0, Int(g.body) < bodyCount, moving[base + Int(g.body)] > 0 { Rollout.hold(world, Int(g.body), g) }
            return ok
        }

        /// The next row's velocities, once the world is there: rows 1, 2 to 0, 1, and u(t + 1) the step velocity from
        /// the window's poses (the last `capture`'s) to the world's now, plus the kicks (each body's velocity now less
        /// its velocity in `before`, the bodies before the row's commands; nil: none).
        package mutating func advance(kicks before: [GPUPhysicsBody]?) {
            let dt = PhysicsWorld.stepLength, stateWidth = Episode.stateWidth, world = world
            let state = window.episode.state   // (read while the u rows are written)
            window.motion.u.withUnsafeMutableBufferPointer { u in
                state.withUnsafeBufferPointer { x in
                    world.bodies.withUnsafeBufferPointer { bodies in
                        if let before {
                            before.withUnsafeBufferPointer { before in
                                Rollout.advanceVelocities(u, x, bodies, kicks: before, dt: dt, stateWidth: stateWidth)
                            }
                        } else {
                            Rollout.advanceVelocities(u, x, bodies, kicks: nil, dt: dt, stateWidth: stateWidth)
                        }
                    }
                }
            }
        }
    }

    // MARK: A step's loops over the bodies (the fast subset: Tools/perf/hot-functions.txt; the app's stepper runs them
    // every step). Physics' constants are passed in: a static let of another module is a call.

    /// The bodies' poses into row `row` of a window's state.
    static func writePoses(_ b: UnsafeBufferPointer<GPUPhysicsBody>, into x: UnsafeMutableBufferPointer<Float>, row: Int, stateWidth: Int) {
        let B = b.count
        for i in 0..<B {
            let s = (row * B + i) * stateWidth
            x[s] = b[i].position.x; x[s + 1] = b[i].position.y; x[s + 2] = b[i].position.z
            x[s + 3] = b[i].rotation.x; x[s + 4] = b[i].rotation.y; x[s + 5] = b[i].rotation.z; x[s + 6] = b[i].rotation.w
        }
    }

    /// The moving bodies (`moving[base + i] > 0`) stepped by `out` (Track.move); false if an output wasn't finite.
    static func moveBodies(_ bodies: UnsafeMutableBufferPointer<GPUPhysicsBody>, _ constants: UnsafeBufferPointer<BodyConstants>,
                           _ u: UnsafeBufferPointer<Float>, _ out: UnsafeBufferPointer<Float>, base: Int, moving: UnsafeBufferPointer<Float>,
                           dt: Float, asleep: UInt32) -> Bool {
        let B = bodies.count
        var ok = true
        for i in 0..<B where moving[base + i] > 0 {
            let o = (base + i) * 6, h = (2 * B + i) * 6, r = FeatureBuilder.spinRadius(constants[i])
            let v = SIMD3(u[h], u[h + 1], u[h + 2]) + SIMD3(out[o], out[o + 1], out[o + 2])
            let w = SIMD3(u[h + 3], u[h + 4], u[h + 5]) + SIMD3(out[o + 3], out[o + 4], out[o + 5]) / r
            var b = bodies[i]
            let x = dropW(b.position), q = b.rotation
            let (x1, q1) = integrate(x, q, v, w, dt)
            guard x1.x.isFinite && x1.y.isFinite && x1.z.isFinite && q1.x.isFinite && q1.y.isFinite && q1.z.isFinite && q1.w.isFinite else {
                ok = false
                continue
            }
            b.prevPosition = SIMD4(x, b.prevPosition.w)
            b.prevRotation = q
            b.position = SIMD4(x1, b.position.w)
            b.rotation = q1
            b.velocity = SIMD4(v, b.velocity.w)
            b.angular = SIMD4(w, b.angular.w)
            if b.info.y & asleep != 0 {   // (the held body, as the solver's integrate wakes it)
                b.info.y &= ~asleep
                b.prevPosition.w = 0
            }
            bodies[i] = b
        }
        return ok
    }

    /// The held body (`world.grab`) pulled to the target after the network's step, as the solver pulls it: its anchor a
    /// fraction (`PhysicsWorld.holdPull`) of the way there once per substep (`PhysicsWorld.hold`), on the pose the network
    /// gave; its step velocities then found from where it ends (training's u, so the pull carries into the next steps,
    /// as the solver's does). The grab is a constraint the user drags, not dynamics: the network never saw the held
    /// point far from its target (the solver keeps it within about a centimetre), so on its own it drags behind.
    static func hold(_ world: PhysicsWorld, _ i: Int, _ g: GPUPhysicsGrab) {
        var b = world.bodies[i]
        let x0 = dropW(b.prevPosition), q0 = b.prevRotation, dt = PhysicsWorld.stepLength
        for _ in 0..<world.substeps { PhysicsWorld.hold(&b, g) }
        let x1 = dropW(b.position), q1 = b.rotation
        guard x1.x.isFinite && x1.y.isFinite && x1.z.isFinite && q1.x.isFinite && q1.y.isFinite && q1.z.isFinite && q1.w.isFinite else { return }
        b.velocity = SIMD4(stepVelocity(x0, x1, dt), b.velocity.w)
        b.angular = SIMD4(stepAngular(q0, q1, dt), b.angular.w)
        world.bodies[i] = b
    }

    /// A window's velocity rows moved on a row (Track.advance): rows 1, 2 to 0, 1, and row 2 the step velocities from
    /// the state's row 2 to the bodies now, plus their kicks (velocity now less in `kicks`).
    static func advanceVelocities(_ u: UnsafeMutableBufferPointer<Float>, _ x: UnsafeBufferPointer<Float>, _ bodies: UnsafeBufferPointer<GPUPhysicsBody>,
                                  kicks before: UnsafeBufferPointer<GPUPhysicsBody>?, dt: Float, stateWidth: Int) {
        let B = bodies.count
        for m in 0..<(2 * B * 6) { u[m] = u[m + B * 6] }   // (rows 1, 2 to 0, 1)
        for i in 0..<B {
            let s = (2 * B + i) * stateWidth, b = bodies[i]
            var v = stepVelocity(SIMD3(x[s], x[s + 1], x[s + 2]), dropW(b.position), dt)
            var w = stepAngular(SIMD4(x[s + 3], x[s + 4], x[s + 5], x[s + 6]), b.rotation, dt)
            if let before {
                v += dropW(b.velocity) - dropW(before[i].velocity)
                w += dropW(b.angular) - dropW(before[i].angular)
            }
            let o = (2 * B + i) * 6
            u[o] = v.x; u[o + 1] = v.y; u[o + 2] = v.z
            u[o + 3] = w.x; u[o + 4] = w.y; u[o + 5] = w.z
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

    /// Where its tracks' edges come from: the network's (`Surrogate.contacts`).
    package let contacts: ContactSource

    package init(network: SurrogateNetwork, normaliser: Normaliser, contacts: ContactSource = .narrow) {
        self.contacts = contacts
        self.network = network
        self.normaliser = normaliser
        scale = GraphWriter.Scale(normaliser)
    }

    /// A world (built from `spec`, `PileScene.world`; any earlier use of it is forgotten) set to row `row` of a
    /// recorded episode, its velocity history the episode's (`motion`). Returns the track's index. `wake` wakes the
    /// row's sleepers where they lie, their velocities zeroed, as a shot or a grab wakes its neighbours (the rollout
    /// fine-tuning's rest items).
    @discardableResult
    package func add(spec: PileSpec, world: PhysicsWorld, constants: [BodyConstants], episode e: Episode, motion: EpisodeMotion, row: Int,
                     wake: Bool = false) -> Int {
        precondition(row <= e.steps && world.bodies.count == e.bodyCount)
        StepContacts.load(e, row: row, into: world)
        for i in world.bodies.indices {
            // (No still time: the episode doesn't keep it. A body asleep in the row stays so until woken.)
            world.bodies[i].prevPosition = SIMD4(PhysicsMath.xyz(world.bodies[i].position), 0)
            world.bodies[i].prevRotation = world.bodies[i].rotation
            if wake && world.bodies[i].info.y & PhysicsWorld.asleep != 0 {
                world.bodies[i].info.y &= ~PhysicsWorld.asleep
                world.bodies[i].velocity = SIMD4(.zero, world.bodies[i].velocity.w)
                world.bodies[i].angular = SIMD4(.zero, world.bodies[i].angular.w)
            }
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
        tracks.append(Track(spec: spec, world: world, constants: constants, row: row, u: u, contacts: contacts))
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
            tracks[k].capture()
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
        let values = Rollout.predict(network, normaliser, batch)
        timing.network += Date().timeIntervalSince(t0)
        timing.steps += 1
        timing.graphs += batch.nodeStarts.count - 1
        return values
    }

    /// `network`'s output for a batch the writer scaled (`predict`).
    /// No body moving (a settled pile: all asleep or disabled), no network call: only the moving bodies' outputs are read.
    package static func predict(_ network: SurrogateNetwork, _ normaliser: Normaliser, _ batch: GraphBatch) -> [Float] {
        if !batch.moving.contains(where: { $0 > 0 }) { return [Float](repeating: 0, count: batch.nodeCount * FeatureLayout.target) }
        let out = normaliser.targets(network(normaliser.tensors(batch)))
        eval(out)
        return out.asArray(Float.self)
    }

    /// The step's end on each world: its moving bodies stepped by `out` (`predict`'s, for `batch` of `which`), the
    /// world's step ended, its next row's commands applied and its velocities found.
    package func finish(_ which: [Int], _ batch: GraphBatch, _ out: [Float]) {
        for (j, k) in which.enumerated() {
            let t0 = Date()
            guard let (p, start) = tracks[k].pending else { preconditionFailure("finish before begin") }
            tracks[k].pending = nil
            let world = tracks[k].world, base = Int(batch.nodeStarts[j])
            let ok = out.withUnsafeBufferPointer { out in
                batch.moving.withUnsafeBufferPointer { moving in tracks[k].move(out, base: base, moving: moving) }
            }
            if !ok { tracks[k].failures += 1 }
            let t1 = Date()
            timing.integrate += t1.timeIntervalSince(t0)

            PhysicsPool.shared.run { world.endStep(p, start) }
            let row = tracks[k].row + 1
            tracks[k].row = row
            var before: [GPUPhysicsBody]?
            if let spec = tracks[k].spec {
                if spec.events.contains(where: { $0.step == row }) { before = world.bodies }
                PileScene.apply(spec, step: row, to: world)
            }
            // The row's step velocities: from the last row's poses (the window's row 2) to these, plus the kicks.
            tracks[k].advance(kicks: before)
            timing.physics += Date().timeIntervalSince(t1)
        }
    }
}
