import Foundation
import simd
import EngineCore
import Physics

// The surrogate's inputs (FeatureLayout, GraphBatch.swift): a step's graph from the bodies' states, their velocity
// history and the step's contacts. Training builds a step's `FrameInput` from an episode's rows
// (`FrameInput.episode`); the runtime (M4) from the live world and the history it keeps. Both then call
// `FeatureBuilder.graph`, so the network sees the same numbers in both.
//
// Velocities are step velocities: what took a body from one row to the next (`stepVelocity`, `stepAngular`), plus
// what the step's shots and blasts gave it at its start (the episode's kicks). XPBD's own end-of-step velocity isn't
// how far a body went over the step; these are, and `integrate` inverts them exactly.

/// What a body is, for the network: fixed for an episode.
package struct BodyConstants {
    /// Box, sphere, cylinder.
    package var kind = SIMD3<Float>()
    /// Its half extents along its body axes (its principal axes).
    package var extents = SIMD3<Float>()
    package var logMass: Float = 0
    package var logMoments = SIMD3<Float>()
    package var friction: Float = 0
    package var restitution: Float = 0
    /// Its bounding radius about its centre of mass.
    package var radius: Float = 0

    /// Per body of `world` (built from `spec`: the pile's bodies, then the shots' balls).
    package static func of(_ spec: PileSpec, _ world: PhysicsWorld) -> [BodyConstants] {
        of(shapes: world.bodies.indices.map { i in i < spec.bodies.count ? spec.bodies[i].shape : .sphere(radius: 0.045) }, world)
    }

    /// Per body of `world`, body i of shape `shapes[i]`.
    package static func of(shapes: [PileShape], _ world: PhysicsWorld) -> [BodyConstants] {
        precondition(shapes.count == world.bodies.count)
        return world.bodies.indices.map { i in
            let b = world.bodies[i]
            let shape = shapes[i]
            var c = BodyConstants()
            let local: SIMD3<Float>   // (along the shape's own axes)
            switch shape {
            case .box(let h): c.kind = [1, 0, 0]; local = h
            case .sphere(let r): c.kind = [0, 1, 0]; local = SIMD3(repeating: r)
            case .cylinder(let h, let r): c.kind = [0, 0, 1]; local = SIMD3(r, h, r)
            // (The kinds the networks so far never saw, as the nearest one they know, with their box's extents: a
            // stand-in that lets today's networks be measured on them, until the shape descriptor replaces the one-hot.)
            case .capsule, .cone, .torus: c.kind = [0, 0, 1]; local = shape.halfExtents
            case .cell, .volume: c.kind = [1, 0, 0]; local = shape.halfExtents
            }
            // Body axis k, in shape space, reaches sum_j |R_jk| e_j (R: body -> shape space).
            let q = world.shapes[Int(b.info.x)].comRotation
            for k in 0..<3 {
                var axis = SIMD3<Float>.zero
                axis[k] = 1
                c.extents[k] = simd_reduce_add(abs(PhysicsMath.qrot(q, axis)) * local)
            }
            c.logMass = b.position.w > 0 ? -log(b.position.w) : 0
            c.logMoments = SIMD3(-log(max(b.invInertia.x, 1e-12)), -log(max(b.invInertia.y, 1e-12)), -log(max(b.invInertia.z, 1e-12)))
            c.friction = b.velocity.w
            c.restitution = b.angular.w
            c.radius = b.invInertia.w
            return c
        }
    }
}

// MARK: Step velocities

/// What took a body from `x0` to `x1` over a step.
@inline(__always) package func stepVelocity(_ x0: SIMD3<Float>, _ x1: SIMD3<Float>, _ dt: Float) -> SIMD3<Float> {
    (x1 - x0) / dt
}

/// The world-space angular velocity that turns `q0` into `q1` over a step (the shorter way): 2 log(q1 q0*) / dt.
@inline(__always) package func stepAngular(_ q0: SIMD4<Float>, _ q1: SIMD4<Float>, _ dt: Float) -> SIMD3<Float> {
    var d = quatMultiply(q1, quatConjugate(q0))   // (EngineCore's, inlined: no call across modules)
    if d.w < 0 { d = -d }
    let v = SIMD3(d.x, d.y, d.z), s = length(v)
    guard s > 1e-8 else { return 2 * v / dt }
    return v / s * (2 * atan2(s, d.w) / dt)
}

/// A step of `v`, `w` from `x`, `q`: the inverse of `stepVelocity` and `stepAngular`.
@inline(__always) package func integrate(_ x: SIMD3<Float>, _ q: SIMD4<Float>, _ v: SIMD3<Float>, _ w: SIMD3<Float>, _ dt: Float)
    -> (SIMD3<Float>, SIMD4<Float>) {
    let angle = length(w) * dt
    let turn: SIMD4<Float>
    if angle > 1e-8 {
        let axis = w / length(w)
        turn = SIMD4(axis * sin(angle / 2), cos(angle / 2))
    } else {
        turn = SIMD4(w * (dt / 2), 1)
    }
    let q1 = quatMultiply(turn, q)
    return (x + v * dt, q1 / length(q1))
}

// MARK: A step's input

/// A step's bodies as the features read them: flat arrays, B bodies. `history` per body is u(t), ω(t), u(t-1),
/// ω(t-1), u(t-2), ω(t-2) (18 floats): step velocities plus kicks.
package struct FrameInput {
    package var bodyCount: Int
    package var positions: [SIMD3<Float>]
    package var rotations: [SIMD4<Float>]
    package var history: [Float]
    /// `info.y` after the step's waking.
    package var flags: [UInt32]
    /// The held body (-1: none), its anchor (body space) and the grab's target (world).
    package var held: Int = -1
    package var anchor = SIMD3<Float>()
    package var target = SIMD3<Float>()
    /// The step's pairs (StepContacts' layout): A, B (B < 0: static -1 - B), and their data.
    package var pairBodies: ArraySlice<Int32>
    package var pairData: ArraySlice<Float>

    package static let historyWidth = 18

    /// Row `t` of an episode, with its step's contacts. Before row 0 the history repeats row 0's own velocities
    /// (the solver's, as the episode starts them).
    package static func episode(_ e: Episode, _ contacts: StepContacts, step t: Int) -> FrameInput {
        precondition(t < contacts.steps && t < e.steps)
        let B = e.bodyCount, dt = PhysicsWorld.stepLength
        var positions = [SIMD3<Float>](repeating: .zero, count: B), rotations = [SIMD4<Float>](repeating: .zero, count: B)
        var history = [Float](repeating: 0, count: B * historyWidth)
        let kicks = kicksAt(e, steps: max(t - 2, 0)...t)
        for i in 0..<B {
            let s = e.stateIndex(t, i)
            positions[i] = SIMD3(e.state[s], e.state[s + 1], e.state[s + 2])
            rotations[i] = SIMD4(e.state[s + 3], e.state[s + 4], e.state[s + 5], e.state[s + 6])
            for k in 0..<3 {
                let (v, w) = velocity(e, kicks, row: t - k, body: i, dt: dt)
                let h = i * historyWidth + 6 * k
                history[h] = v.x; history[h + 1] = v.y; history[h + 2] = v.z
                history[h + 3] = w.x; history[h + 4] = w.y; history[h + 5] = w.z
            }
        }
        let g = t * Episode.grabWidth
        let held = e.grab[g + 3] > 0 ? Int(e.grab[g + 7]) : -1
        let lo = Int(contacts.pairStarts[t]), hi = Int(contacts.pairStarts[t + 1])
        return FrameInput(bodyCount: B, positions: positions, rotations: rotations, history: history,
                          flags: Array(contacts.flags[(t * B)..<((t + 1) * B)]), held: held,
                          anchor: SIMD3(e.grab[g + 4], e.grab[g + 5], e.grab[g + 6]), target: SIMD3(e.grab[g], e.grab[g + 1], e.grab[g + 2]),
                          pairBodies: contacts.pairBodies[(2 * lo)..<(2 * hi)],
                          pairData: contacts.pairData[(StepContacts.pairWidth * lo)..<(StepContacts.pairWidth * hi)])
    }

    /// The kicks of these steps, by (step, body).
    static func kicksAt(_ e: Episode, steps: ClosedRange<Int>) -> [SIMD2<Int32>: (SIMD3<Float>, SIMD3<Float>)] {
        var out: [SIMD2<Int32>: (SIMD3<Float>, SIMD3<Float>)] = [:]
        let w = Episode.kickWidth
        for k in 0..<(e.kicks.count / w) {
            let step = Int(e.kicks[k * w])
            guard steps.contains(step) else { continue }
            let r = k * w
            out[SIMD2(Int32(step), Int32(e.kicks[r + 1]))] = (SIMD3(e.kicks[r + 2], e.kicks[r + 3], e.kicks[r + 4]),
                                                            SIMD3(e.kicks[r + 5], e.kicks[r + 6], e.kicks[r + 7]))
        }
        return out
    }

    /// u(t), ω(t) of a body at row `t`: the step velocity from row t - 1 (row 0, and before it: the solver's own) plus
    /// row t's kick.
    static func velocity(_ e: Episode, _ kicks: [SIMD2<Int32>: (SIMD3<Float>, SIMD3<Float>)], row t: Int, body i: Int, dt: Float)
        -> (SIMD3<Float>, SIMD3<Float>) {
        let x = e.state
        if t <= 0 {
            let s = e.stateIndex(0, i)
            return (SIMD3(x[s + 7], x[s + 8], x[s + 9]), SIMD3(x[s + 10], x[s + 11], x[s + 12]))
        }
        let a = e.stateIndex(t - 1, i), b = e.stateIndex(t, i)
        var v = stepVelocity(SIMD3(x[a], x[a + 1], x[a + 2]), SIMD3(x[b], x[b + 1], x[b + 2]), dt)
        var w = stepAngular(SIMD4(x[a + 3], x[a + 4], x[a + 5], x[a + 6]), SIMD4(x[b + 3], x[b + 4], x[b + 5], x[b + 6]), dt)
        if let (dv, dw) = kicks[SIMD2(Int32(t), Int32(i))] {
            v += dv
            w += dw
        }
        return (v, w)
    }

    /// The step's targets from the episode's next row: ṽ(t+1) - u(t), ω̃(t+1) - ω(t), per body ([B x 6]).
    package static func targets(_ e: Episode, step t: Int, history: [Float]) -> [Float] {
        let B = e.bodyCount, dt = PhysicsWorld.stepLength
        var out = [Float](repeating: 0, count: B * FeatureLayout.target)
        for i in 0..<B {
            let a = e.stateIndex(t, i), b = e.stateIndex(t + 1, i), x = e.state
            let v = stepVelocity(SIMD3(x[a], x[a + 1], x[a + 2]), SIMD3(x[b], x[b + 1], x[b + 2]), dt)
            let w = stepAngular(SIMD4(x[a + 3], x[a + 4], x[a + 5], x[a + 6]), SIMD4(x[b + 3], x[b + 4], x[b + 5], x[b + 6]), dt)
            let h = i * FrameInput.historyWidth
            for k in 0..<3 {
                out[i * 6 + k] = v[k] - history[h + k]
                out[i * 6 + 3 + k] = w[k] - history[h + 3 + k]
            }
        }
        return out
    }
}

// MARK: The graph

package enum FeatureBuilder {
    /// Velocity noise for training (GNS): a random walk over the history, `linear` m/s and `angular` rad/s at its
    /// newest entry.
    package struct Noise {
        package var linear: Float
        package var angular: Float
        package init(linear: Float, angular: Float) {
            self.linear = linear
            self.angular = angular
        }
    }

    /// Adds `noise` to the frame's history (newest entry the walk's end) and to `targets` the other way, so that the
    /// network learns to step back to the true motion.
    package static func addNoise(_ noise: Noise, to frame: inout FrameInput, targets: inout [Float], rng: inout SplitMix64) {
        let third = Float(1.0 / 3.0).squareRoot()
        for i in 0..<frame.bodyCount where PhysicsWorld.moves(flags: frame.flags[i]) {
            var walk = SIMD3<Float>.zero, turn = SIMD3<Float>.zero
            for k in stride(from: 2, through: 0, by: -1) {   // (oldest first)
                walk += gaussian3(&rng) * (noise.linear * third)
                turn += gaussian3(&rng) * (noise.angular * third)
                let h = i * FrameInput.historyWidth + 6 * k
                for c in 0..<3 {
                    frame.history[h + c] += walk[c]
                    frame.history[h + 3 + c] += turn[c]
                }
            }
            for c in 0..<3 {
                targets[i * 6 + c] -= walk[c]
                targets[i * 6 + 3 + c] -= turn[c]
            }
        }
    }

    static func gaussian3(_ rng: inout SplitMix64) -> SIMD3<Float> {
        func one() -> Float {
            let u = max(rng.next(), 1e-7), v = rng.next()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
        return SIMD3(one(), one(), one())
    }

    /// The length a body's angular velocities are scaled by in the graph (its nodes' history and its targets):
    /// its bounding radius, so that they are its surface's speed (m/s) like its linear ones.
    @inline(__always) package static func spinRadius(_ c: BodyConstants) -> Float { max(c.radius, 0.01) }

    /// A graph's targets (or a network's output, once unscaled by `Normaliser.targets`) back in m/s and rad/s per body:
    /// the angular ones divided by `spinRadius`. [B x 6] in place.
    package static func stepTargets(_ constants: [BodyConstants], _ scaled: inout [Float]) {
        for i in constants.indices {
            let r = spinRadius(constants[i])
            for k in 3..<6 { scaled[i * 6 + k] /= r }
        }
    }

    /// The step's graph (not normalised). `targets` [B x 6] (m/s, rad/s) or nil (the runtime: zeros); the graph's are
    /// scaled (`spinRadius`).
    package static func graph(_ constants: [BodyConstants], _ f: FrameInput, targets: [Float]? = nil) -> GraphBatch {
        let B = f.bodyCount, N = FeatureLayout.node, E = FeatureLayout.edge
        var g = GraphBatch()
        g.nodeCount = B
        g.nodeStarts = [0, Int32(B)]
        g.nodes = [Float](repeating: 0, count: B * N)
        g.moving = [Float](repeating: 0, count: B)
        g.targets = [Float](repeating: 0, count: B * FeatureLayout.target)
        g.radii = constants.prefix(B).map(FeatureBuilder.spinRadius)
        for i in 0..<B {
            let o = i * N, c = constants[i], q = f.rotations[i], r = FeatureBuilder.spinRadius(c)
            // (Angular velocities as their speed at the body's surface, ω r: a small body's spins are far faster
            // for the same push, and as rad/s they swamped the loss. `stepTargets` undoes it.)
            for k in 0..<FrameInput.historyWidth {
                g.nodes[o + k] = f.history[i * FrameInput.historyWidth + k] * (k % 6 < 3 ? 1 : r)
            }
            let ex = PhysicsMath.qrot(q, [1, 0, 0]), ey = PhysicsMath.qrot(q, [0, 1, 0])
            g.nodes[o + 18] = ex.x; g.nodes[o + 19] = ex.y; g.nodes[o + 20] = ex.z
            g.nodes[o + 21] = ey.x; g.nodes[o + 22] = ey.y; g.nodes[o + 23] = ey.z
            g.nodes[o + 24] = c.kind.x; g.nodes[o + 25] = c.kind.y; g.nodes[o + 26] = c.kind.z
            g.nodes[o + 27] = c.extents.x; g.nodes[o + 28] = c.extents.y; g.nodes[o + 29] = c.extents.z
            g.nodes[o + 30] = c.logMass
            g.nodes[o + 31] = c.logMoments.x; g.nodes[o + 32] = c.logMoments.y; g.nodes[o + 33] = c.logMoments.z
            g.nodes[o + 34] = c.friction; g.nodes[o + 35] = c.restitution
            let held = i == f.held
            if held {
                let pull = f.target - (f.positions[i] + PhysicsMath.qrot(q, f.anchor))
                g.nodes[o + 36] = 1
                g.nodes[o + 37] = pull.x; g.nodes[o + 38] = pull.y; g.nodes[o + 39] = pull.z
            }
            g.nodes[o + 40] = f.flags[i] & PhysicsWorld.asleep != 0 ? 1 : 0
            // (The solver moves a held body even asleep: `integrate` wakes it.)
            let moves = PhysicsWorld.moves(flags: f.flags[i]) || (held && f.flags[i] & PhysicsWorld.disabledBit == 0)
            g.moving[i] = moves ? 1 : 0
            if moves, let t = targets {
                for k in 0..<6 { g.targets[i * 6 + k] = t[i * 6 + k] * (k < 3 ? 1 : r) }
            }
        }

        // Edges: two per body pair (one into each), one per static pair (into the body).
        let pairs = f.pairBodies.count / 2
        g.edges.reserveCapacity(2 * pairs * E)
        let pb = Array(f.pairBodies), pd = Array(f.pairData), W = StepContacts.pairWidth
        var incoming = [[(sep: Float, edge: Int32, isStatic: Bool)]](repeating: [], count: B)
        func velocityAt(_ i: Int, _ r: SIMD3<Float>) -> SIMD3<Float> {
            let h = i * FrameInput.historyWidth
            let v = SIMD3(f.history[h], f.history[h + 1], f.history[h + 2]), w = SIMD3(f.history[h + 3], f.history[h + 4], f.history[h + 5])
            return v + cross(w, r)
        }
        // A row (FeatureLayout.edge): 0-2 the sender's centre less the receiver's, 3 its length over their radii,
        // 4 separation, 5-7 normal into the receiver, 8-10 the contact point from the receiver's centre, 11-13 from
        // the sender's, 14 contacts over the most, 15-17 the sender's contact point's velocity less the receiver's,
        // 18 static. A static edge's sender-side entries (0-3, 11-13) are 0, and its sender's velocity is 0.
        func edge(receiver r: Int, sender s: Int?, sep: Float, normal n: SIMD3<Float>, pr: SIMD3<Float>, ps: SIMD3<Float>, count: Float) {
            let xr = f.positions[r]
            let rr = pr - xr
            var row = [Float](repeating: 0, count: E)
            var relative = -velocityAt(r, rr)
            if let s {
                let xs = f.positions[s], rs = ps - xs, d = xs - xr
                row[0] = d.x; row[1] = d.y; row[2] = d.z
                row[3] = length(d) / max(constants[r].radius + constants[s].radius, 1e-4)
                row[11] = rs.x; row[12] = rs.y; row[13] = rs.z
                relative += velocityAt(s, rs)
            } else {
                row[18] = 1
            }
            row[4] = sep
            row[5] = n.x; row[6] = n.y; row[7] = n.z
            row[8] = rr.x; row[9] = rr.y; row[10] = rr.z
            row[14] = count / Float(PhysicsWorld.maxContacts)
            row[15] = relative.x; row[16] = relative.y; row[17] = relative.z
            let e = Int32(g.edgeCount)
            g.edges += row
            g.senders.append(Int32(s ?? r))
            g.receivers.append(Int32(r))
            g.edgeCount += 1
            incoming[r].append((sep, e, s == nil))
        }
        for p in 0..<pairs {
            let a = Int(pb[2 * p]), b = Int(pb[2 * p + 1]), d = p * W
            let sep = pd[d], n = SIMD3(pd[d + 1], pd[d + 2], pd[d + 3])
            let pa = SIMD3(pd[d + 4], pd[d + 5], pd[d + 6]), pbw = SIMD3(pd[d + 7], pd[d + 8], pd[d + 9]), count = pd[d + 10]
            if b >= 0 {
                edge(receiver: a, sender: b, sep: sep, normal: n, pr: pa, ps: pbw, count: count)
                edge(receiver: b, sender: a, sep: sep, normal: -n, pr: pbw, ps: pa, count: count)
            } else {
                edge(receiver: a, sender: nil, sep: sep, normal: n, pr: pa, ps: pbw, count: count)
            }
        }

        // The neighbour MLP's lists: the nearest body edges, then the nearest static ones.
        let K = FeatureLayout.neighbours
        g.neighbours = [Int32](repeating: -1, count: B * K)
        for i in 0..<B {
            let mine = incoming[i].sorted { $0.sep != $1.sep ? $0.sep < $1.sep : $0.edge < $1.edge }
            var nb = 0, ns = 0
            for m in mine {
                if m.isStatic {
                    guard ns < FeatureLayout.neighbourStatics else { continue }
                    g.neighbours[i * K + FeatureLayout.neighbourBodies + ns] = m.edge
                    ns += 1
                } else {
                    guard nb < FeatureLayout.neighbourBodies else { continue }
                    g.neighbours[i * K + nb] = m.edge
                    nb += 1
                }
            }
        }
        return g
    }
}

extension PhysicsWorld {
    /// `moves` from a body's flags alone (the features have no body records): enabled and awake. (A body that never
    /// moves has an inverse mass of 0; the piles have none.)
    @inline(__always) package static func moves(flags: UInt32) -> Bool {
        flags & (physicsAsleep | physicsDisabledBit | physicsKinematicBit) == 0   // (the inlinable constants: a static let is a call here)
    }
}
