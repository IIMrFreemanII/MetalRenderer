import Foundation
import simd
import EngineCore
import Physics

// The training batches' fast path (the data-oriented skill's subset): an episode's velocities and targets found
// once when it is loaded (`EpisodeMotion`), then a batch's graphs written straight into one set of flat buffers, each
// graph its own node and edge ranges, on every core, scaled as they're written (`GraphWriter.batch`). No allocation,
// dictionary, closure or sort per element.
//
// FeatureBuilder.graph (Features.swift) is the reference it must match: GraphWriterTests checks the two agree.

/// An episode's per-row velocities and targets, found once (`stepVelocity`, `stepAngular`, the kicks) instead of per
/// graph.
package struct EpisodeMotion {
    /// [(T+1) x B x 6]: u(t), ω(t) per row and body: the step velocity from row t - 1 plus row t's kick (row 0: the
    /// solver's own), as `FrameInput.episode`'s history.
    package var u: [Float]
    /// [T x B x 6]: the step's targets, ṽ(t+1) - u(t) and ω̃(t+1) - ω(t), as `FrameInput.targets` (m/s, rad/s).
    package var targets: [Float]

    package init(_ e: Episode) {
        let B = e.bodyCount, T = e.steps, dt = PhysicsWorld.stepLength
        var u = [Float](repeating: 0, count: (T + 1) * B * 6)
        var targets = [Float](repeating: 0, count: T * B * 6)
        e.state.withUnsafeBufferPointer { x in
            u.withUnsafeMutableBufferPointer { u in
                targets.withUnsafeMutableBufferPointer { out in
                    for i in 0..<B {   // (row 0: the solver's velocities)
                        let s = i * Episode.stateWidth
                        for k in 0..<6 { u[i * 6 + k] = x[s + 7 + k] }
                    }
                    for t in 1...max(T, 1) where t <= T {
                        for i in 0..<B {
                            let a = ((t - 1) * B + i) * Episode.stateWidth, b = (t * B + i) * Episode.stateWidth
                            let v = stepVelocity(SIMD3(x[a], x[a + 1], x[a + 2]), SIMD3(x[b], x[b + 1], x[b + 2]), dt)
                            let w = stepAngular(SIMD4(x[a + 3], x[a + 4], x[a + 5], x[a + 6]), SIMD4(x[b + 3], x[b + 4], x[b + 5], x[b + 6]), dt)
                            let o = (t * B + i) * 6, p = ((t - 1) * B + i) * 6
                            // The target of step t - 1: where it went, less where it started.
                            for k in 0..<3 {
                                out[p + k] = v[k] - u[p + k]
                                out[p + 3 + k] = w[k] - u[p + 3 + k]
                                u[o + k] = v[k]
                                u[o + 3 + k] = w[k]
                            }
                        }
                        // Row t's kicks (its shots and blasts) after its step velocities: the next step starts from them.
                        // (The target above, of step t - 1, ends at the step velocity, before them.)
                        for k in stride(from: 0, to: e.kicks.count, by: Episode.kickWidth) where Int(e.kicks[k]) == t {
                            let o = (t * B + Int(e.kicks[k + 1])) * 6
                            for c in 0..<6 { u[o + c] += e.kicks[k + 2 + c] }
                        }
                    }
                }
            }
        }
        self.u = u
        self.targets = targets
    }
}

/// An episode ready for the writer: its rows, contacts, motion and constants.
package struct LoadedEpisode {
    package var episode: Episode
    package var contacts: StepContacts
    package var motion: EpisodeMotion
    package var constants: [BodyConstants]

    package init(episode: Episode, contacts: StepContacts, constants: [BodyConstants]) {
        self.episode = episode
        self.contacts = contacts
        self.constants = constants
        motion = EpisodeMotion(episode)
    }

    /// With its motion as it is (a rollout's window: Rollout.swift).
    package init(episode: Episode, contacts: StepContacts, motion: EpisodeMotion, constants: [BodyConstants]) {
        self.episode = episode
        self.contacts = contacts
        self.motion = motion
        self.constants = constants
    }
}

extension EpisodeMotion {
    package init(u: [Float], targets: [Float]) {
        self.u = u
        self.targets = targets
    }
}

package enum GraphWriter {
    /// One graph of a batch: an episode's step, and the seed of its noise.
    package struct Item {
        package var episode: Int   // (into the batch's episodes)
        package var step: Int
        package var noiseSeed: UInt64
        package init(episode: Int, step: Int, noiseSeed: UInt64) {
            self.episode = episode
            self.step = step
            self.noiseSeed = noiseSeed
        }
    }

    /// The scaling written with the values: (x - mean) x invStd per channel (nil: as they are).
    package struct Scale {
        var nodeMean: [Float], nodeInv: [Float]
        var edgeMean: [Float], edgeInv: [Float]
        var targetMean: [Float], targetInv: [Float]
        package init(_ n: Normaliser) {
            nodeMean = n.nodeMean; nodeInv = n.nodeStd.map { 1 / $0 }
            edgeMean = n.edgeMean; edgeInv = n.edgeStd.map { 1 / $0 }
            targetMean = n.targetMean; targetInv = n.targetStd.map { 1 / $0 }
        }
    }

    /// The batch of these graphs. With `scale`, the values are scaled, the edges have the extra zero row and a missing
    /// neighbour is `edgeCount` (as `Normaliser.tensors` makes them, `normalised` set); without, as
    /// `FeatureBuilder.graph` and `GraphBatch.concat` make them.
    package static func batch(_ episodes: [LoadedEpisode], _ items: [Item], noise: FeatureBuilder.Noise?, scale: Scale?) -> GraphBatch {
        let G = items.count, K = FeatureLayout.neighbours
        // Where each graph's nodes and edges go: a body pair is two edges, a static pair one.
        var nodeStart = [Int](repeating: 0, count: G + 1), edgeStart = [Int](repeating: 0, count: G + 1)
        for (g, item) in items.enumerated() {
            let l = episodes[item.episode]
            let lo = Int(l.contacts.pairStarts[item.step]), hi = Int(l.contacts.pairStarts[item.step + 1])
            var e = 0
            for p in lo..<hi { e += l.contacts.pairBodies[2 * p + 1] >= 0 ? 2 : 1 }
            nodeStart[g + 1] = nodeStart[g] + l.episode.bodyCount
            edgeStart[g + 1] = edgeStart[g] + e
        }
        let N = nodeStart[G], E = edgeStart[G], scaled = scale != nil
        var out = GraphBatch()
        out.nodeCount = N
        out.edgeCount = E
        out.normalised = scaled
        out.nodes = [Float](repeating: 0, count: N * FeatureLayout.node)
        out.edges = [Float](repeating: 0, count: (E + (scaled ? 1 : 0)) * FeatureLayout.edge)
        out.senders = [Int32](repeating: 0, count: E)
        out.receivers = [Int32](repeating: 0, count: E)
        out.neighbours = [Int32](repeating: scaled ? Int32(E) : -1, count: N * K)
        out.moving = [Float](repeating: 0, count: N)
        out.targets = [Float](repeating: 0, count: N * FeatureLayout.target)
        out.radii = [Float](repeating: 0, count: N)
        out.nodeStarts = nodeStart.map(Int32.init)
        var history = [Float](repeating: 0, count: N * FrameInput.historyWidth)   // (raw, noise and all: the edges' velocities)
        var nearest = [Float](repeating: .infinity, count: N * K)                 // (the neighbour slots' separations)

        out.nodes.withUnsafeMutableBufferPointer { nodes in
        out.edges.withUnsafeMutableBufferPointer { edges in
        out.senders.withUnsafeMutableBufferPointer { senders in
        out.receivers.withUnsafeMutableBufferPointer { receivers in
        out.neighbours.withUnsafeMutableBufferPointer { neighbours in
        out.moving.withUnsafeMutableBufferPointer { moving in
        out.targets.withUnsafeMutableBufferPointer { targets in
        out.radii.withUnsafeMutableBufferPointer { radii in
        history.withUnsafeMutableBufferPointer { history in
        nearest.withUnsafeMutableBufferPointer { nearest in
            let buffers = Buffers(nodes: nodes, edges: edges, senders: senders, receivers: receivers, neighbours: neighbours,
                                  moving: moving, targets: targets, radii: radii, history: history, nearest: nearest)
            let perContact = 1 / Float(PhysicsWorld.maxContacts)
            DispatchQueue.concurrentPerform(iterations: G) { g in
                var rng = SplitMix64(seed: items[g].noiseSeed)
                write(episodes[items[g].episode], items[g], nodeBase: nodeStart[g], edgeBase: edgeStart[g], buffers, noise: noise, scale: scale,
                      perContact: perContact, rng: &rng)
            }
        }}}}}}}}}}
        return out
    }

    /// The batch's buffers, each graph writing only its own ranges.
    struct Buffers {
        var nodes: UnsafeMutableBufferPointer<Float>
        var edges: UnsafeMutableBufferPointer<Float>
        var senders: UnsafeMutableBufferPointer<Int32>
        var receivers: UnsafeMutableBufferPointer<Int32>
        var neighbours: UnsafeMutableBufferPointer<Int32>
        var moving: UnsafeMutableBufferPointer<Float>
        var targets: UnsafeMutableBufferPointer<Float>
        var radii: UnsafeMutableBufferPointer<Float>
        var history: UnsafeMutableBufferPointer<Float>
        var nearest: UnsafeMutableBufferPointer<Float>
    }

    /// One graph into its ranges (FeatureBuilder.graph's layout and order).
    /// (Its loop is in Tools/perf/hot-functions.txt: no runtime calls, nothing called across modules. `perContact` is
    /// 1 / PhysicsWorld.maxContacts and `rng` the item's noise, made by the caller: a static let or an init of another
    /// module is a call.)
    static func write(_ l: LoadedEpisode, _ item: Item, nodeBase: Int, edgeBase: Int, _ b: Buffers, noise: FeatureBuilder.Noise?, scale: Scale?,
                      perContact: Float, rng: inout SplitMix64) {
        let e = l.episode, B = e.bodyCount, t = item.step, NW = FeatureLayout.node, EW = FeatureLayout.edge, HW = FrameInput.historyWidth
        let K = FeatureLayout.neighbours, KB = FeatureLayout.neighbourBodies
        let g = t * Episode.grabWidth
        let held = e.grab[g + 3] > 0 ? Int(e.grab[g + 7]) : -1
        let anchor = SIMD3(e.grab[g + 4], e.grab[g + 5], e.grab[g + 6]), grabTarget = SIMD3(e.grab[g], e.grab[g + 1], e.grab[g + 2])
        let third = Float(1.0 / 3.0).squareRoot()
        e.state.withUnsafeBufferPointer { state in
        l.motion.u.withUnsafeBufferPointer { u in
        l.motion.targets.withUnsafeBufferPointer { steps in
        l.constants.withUnsafeBufferPointer { constants in
        l.contacts.flags.withUnsafeBufferPointer { allFlags in
        l.contacts.pairBodies.withUnsafeBufferPointer { pairBodies in
        l.contacts.pairData.withUnsafeBufferPointer { pairData in
            let flags = UnsafeBufferPointer(rebasing: allFlags[(t * B)..<((t + 1) * B)])
            // Nodes, and their raw history (for the edges) and targets.
            for i in 0..<B {
                let n = nodeBase + i, o = n * NW, h = n * HW, c = constants[i], r = FeatureBuilder.spinRadius(c)
                for k in 0..<3 {
                    let row = max(t - k, 0)
                    for j in 0..<6 { b.history[h + 6 * k + j] = u[(row * B + i) * 6 + j] }
                }
                let isHeld = i == held
                let moves = PhysicsWorld.moves(flags: flags[i]) || (isHeld && flags[i] & physicsDisabledBit == 0)
                var target = SIMD8<Float>()
                for j in 0..<6 { target[j] = steps[(t * B + i) * 6 + j] }
                if let noise, PhysicsWorld.moves(flags: flags[i]) {
                    var walk = SIMD3<Float>.zero, turn = SIMD3<Float>.zero
                    for k in stride(from: 2, through: 0, by: -1) {   // (oldest first: FeatureBuilder.addNoise's order)
                        walk += FeatureBuilder.gaussian3(&rng) * (noise.linear * third)
                        turn += FeatureBuilder.gaussian3(&rng) * (noise.angular * third)
                        for j in 0..<3 {
                            b.history[h + 6 * k + j] += walk[j]
                            b.history[h + 6 * k + 3 + j] += turn[j]
                        }
                    }
                    for j in 0..<3 {
                        target[j] -= walk[j]
                        target[3 + j] -= turn[j]
                    }
                }
                for k in 0..<HW { b.nodes[o + k] = b.history[h + k] * (k % 6 < 3 ? 1 : r) }
                let s = (t * B + i) * Episode.stateWidth
                let q = SIMD4(state[s + 3], state[s + 4], state[s + 5], state[s + 6])
                let ex = quatRotate(q, [1, 0, 0]), ey = quatRotate(q, [0, 1, 0])
                b.nodes[o + 18] = ex.x; b.nodes[o + 19] = ex.y; b.nodes[o + 20] = ex.z
                b.nodes[o + 21] = ey.x; b.nodes[o + 22] = ey.y; b.nodes[o + 23] = ey.z
                b.nodes[o + 24] = c.kind.x; b.nodes[o + 25] = c.kind.y; b.nodes[o + 26] = c.kind.z
                b.nodes[o + 27] = c.extents.x; b.nodes[o + 28] = c.extents.y; b.nodes[o + 29] = c.extents.z
                b.nodes[o + 30] = c.logMass
                b.nodes[o + 31] = c.logMoments.x; b.nodes[o + 32] = c.logMoments.y; b.nodes[o + 33] = c.logMoments.z
                b.nodes[o + 34] = c.friction; b.nodes[o + 35] = c.restitution
                if isHeld {
                    let pull = grabTarget - (SIMD3(state[s], state[s + 1], state[s + 2]) + quatRotate(q, anchor))
                    b.nodes[o + 36] = 1
                    b.nodes[o + 37] = pull.x; b.nodes[o + 38] = pull.y; b.nodes[o + 39] = pull.z
                }
                b.nodes[o + 40] = flags[i] & physicsAsleep != 0 ? 1 : 0
                b.moving[n] = moves ? 1 : 0
                b.radii[n] = r
                if moves {
                    for j in 0..<6 { b.targets[n * 6 + j] = target[j] * (j < 3 ? 1 : r) }
                }
                if let scale {
                    for k in 0..<NW { b.nodes[o + k] = (b.nodes[o + k] - scale.nodeMean[k]) * scale.nodeInv[k] }
                    if moves { for j in 0..<6 { b.targets[n * 6 + j] = (b.targets[n * 6 + j] - scale.targetMean[j]) * scale.targetInv[j] } }
                }
            }

            // Edges in the pairs' order, two per body pair, one per static pair.
            @inline(__always) func velocityAt(_ n: Int, _ r: SIMD3<Float>) -> SIMD3<Float> {
                let h = n * HW
                return SIMD3(b.history[h], b.history[h + 1], b.history[h + 2]) + cross(SIMD3(b.history[h + 3], b.history[h + 4], b.history[h + 5]), r)
            }
            @inline(__always) func position(_ i: Int) -> SIMD3<Float> {
                let s = (t * B + i) * Episode.stateWidth
                return SIMD3(state[s], state[s + 1], state[s + 2])
            }
            var edge = edgeBase
            @inline(__always) func put(receiver r: Int, sender s: Int, isStatic: Bool, sep: Float, normal: SIMD3<Float>,
                                       pr: SIMD3<Float>, ps: SIMD3<Float>, count: Float) {
                let o = edge * EW, xr = position(r), rr = pr - xr, nr = nodeBase + r
                var relative = -velocityAt(nr, rr)
                if !isStatic {
                    let xs = position(s), rs = ps - xs, d = xs - xr
                    b.edges[o] = d.x; b.edges[o + 1] = d.y; b.edges[o + 2] = d.z
                    b.edges[o + 3] = length(d) / max(constants[r].radius + constants[s].radius, 1e-4)
                    b.edges[o + 11] = rs.x; b.edges[o + 12] = rs.y; b.edges[o + 13] = rs.z
                    relative += velocityAt(nodeBase + s, rs)
                } else {
                    b.edges[o + 18] = 1
                }
                b.edges[o + 4] = sep
                b.edges[o + 5] = normal.x; b.edges[o + 6] = normal.y; b.edges[o + 7] = normal.z
                b.edges[o + 8] = rr.x; b.edges[o + 9] = rr.y; b.edges[o + 10] = rr.z
                b.edges[o + 14] = count * perContact
                b.edges[o + 15] = relative.x; b.edges[o + 16] = relative.y; b.edges[o + 17] = relative.z
                if let scale {
                    for k in 0..<EW { b.edges[o + k] = (b.edges[o + k] - scale.edgeMean[k]) * scale.edgeInv[k] }
                }
                b.senders[edge] = Int32(nodeBase + s)
                b.receivers[edge] = Int32(nr)
                // Into the receiver's nearest slots (bodies first, then statics), by separation; an equal one stays
                // after those already there (the reference's sort by separation, then edge).
                let lo = nr * K + (isStatic ? KB : 0), hi = nr * K + (isStatic ? K : KB)
                if sep < b.nearest[hi - 1] {
                    var k = hi - 1
                    while k > lo && b.nearest[k - 1] > sep {
                        b.nearest[k] = b.nearest[k - 1]
                        b.neighbours[k] = b.neighbours[k - 1]
                        k -= 1
                    }
                    b.nearest[k] = sep
                    b.neighbours[k] = Int32(edge)
                }
                edge += 1
            }
            let lo = Int(l.contacts.pairStarts[t]), hi = Int(l.contacts.pairStarts[t + 1]), W = StepContacts.pairWidth
            for p in lo..<hi {
                let a = Int(pairBodies[2 * p]), code = Int(pairBodies[2 * p + 1]), d = p * W
                let sep = pairData[d], n = SIMD3(pairData[d + 1], pairData[d + 2], pairData[d + 3])
                let pa = SIMD3(pairData[d + 4], pairData[d + 5], pairData[d + 6]), pb = SIMD3(pairData[d + 7], pairData[d + 8], pairData[d + 9])
                let count = pairData[d + 10]
                if code >= 0 {
                    put(receiver: a, sender: code, isStatic: false, sep: sep, normal: n, pr: pa, ps: pb, count: count)
                    put(receiver: code, sender: a, isStatic: false, sep: sep, normal: -n, pr: pb, ps: pa, count: count)
                } else {
                    put(receiver: a, sender: a, isStatic: true, sep: sep, normal: n, pr: pa, ps: pb, count: count)
                }
            }
        }}}}}}}
    }
}
