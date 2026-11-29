import Foundation
import simd
import EngineCore
import Physics

/// Where a step's edges come from (the plan's "learned contacts", .claude/plans/neural-gpu-step.md §6):
/// * `narrow`: the narrow phase's contacts, a pair's deepest (StepContacts.collect): every network so far;
/// * `probe`: no narrow phase. Every pair the broad phase keeps, touching or not, with what two cheap probes find
///   (`ContactProbe`): far fewer distance queries than the narrow phase's samples and refinement.
/// Both fill `StepContacts` in the same layout, so the graph, the normaliser and the network are the same code.
package enum ContactSource: String, CaseIterable, Codable {
    case narrow, probe
}

/// The probe's edges: for each pair the broad phase keeps (its owner's entry, contacts or not), each side's surface
/// point nearest the other side, and the other side's distance there.
///
/// A probe from A towards a point `t`: A's surface point nearest `t` (`q - ∇d_A(q) d_A(q)`, q = t in A's space: exact
/// for spheres and boxes, a Newton step for the SDF shapes), then B's distance and gradient there. Two bodies: a probe
/// from A towards B's centre and one from B towards A's; the edge is the one of smaller separation. A body against a
/// static: one probe, from the body towards the static's surface point nearest its centre.
///
/// An edge's 11 floats are StepContacts' (separation, normal out of B into A, A's point, B's point, then a count): the
/// count is how many of the probes overlap (0, 1 or 2; a static's, 0 or 1).
package enum ContactProbe {
    /// The episode's probe edges: its spec's world given each row in turn, the step's start run on it (its broad
    /// phase and links, as `StepContacts.find`), then the probes over its pairs.
    package static func find(_ spec: PileSpec, _ episode: Episode) -> StepContacts {
        let world = PileScene.world(spec)
        var out = StepContacts(bodyCount: episode.bodyCount)
        for t in 0..<episode.steps {
            StepContacts.load(episode, row: t, into: world)
            PhysicsPool.shared.run { _ = world.beginStep() }
            append(world, to: &out)
        }
        return out
    }

    /// The world's pairs as `beginStep` left them, probed, as `out`'s next step (then counts it).
    package static func append(_ world: PhysicsWorld, to out: inout StepContacts) {
        precondition(world.bodies.count == out.bodyCount)
        let B = out.bodyCount, W = StepContacts.pairWidth, maxPairs = PhysicsWorld.maxPairs, staticBit = PhysicsWorld.staticBit
        let shapes = world   // (its distance and gradient, through its shapes' view)
        var pairs = 0
        world.pairCounts.withUnsafeBufferPointer { counts in for i in 0..<B { pairs += Int(counts[i]) } }
        let first = out.pairBodies.count / 2
        out.pairBodies.append(contentsOf: repeatElement(0, count: 2 * pairs))
        out.pairData.append(contentsOf: repeatElement(0, count: W * pairs))
        out.flags.append(contentsOf: repeatElement(0, count: B))
        var p = first
        world.bodies.withUnsafeBufferPointer { bodies in
        world.statics.withUnsafeBufferPointer { statics in
        world.pairs.withUnsafeBufferPointer { entries in
        world.pairCounts.withUnsafeBufferPointer { counts in
        out.pairBodies.withUnsafeMutableBufferPointer { pairBodies in
        out.pairData.withUnsafeMutableBufferPointer { data in
            for i in 0..<B {
                let a = bodies[i]
                for m in 0..<Int(counts[i]) {
                    let e = i * maxPairs + m, pair = entries[e]
                    guard pair.link == UInt32(e) else { continue }   // (the owner's entry)
                    let isStatic = pair.partner & staticBit != 0
                    let b = isStatic ? statics[Int(pair.partner & ~staticBit)] : bodies[Int(pair.partner)]
                    let edge = isStatic ? probeStatic(shapes, a, b) : probePair(shapes, a, b)
                    pairBodies[2 * p] = Int32(i)
                    pairBodies[2 * p + 1] = isStatic ? -1 - Int32(pair.partner & ~staticBit) : Int32(pair.partner)
                    let o = p * W
                    data[o] = edge.separation
                    data[o + 1] = edge.normal.x; data[o + 2] = edge.normal.y; data[o + 3] = edge.normal.z
                    data[o + 4] = edge.pa.x; data[o + 5] = edge.pa.y; data[o + 6] = edge.pa.z
                    data[o + 7] = edge.pb.x; data[o + 8] = edge.pb.y; data[o + 9] = edge.pb.z
                    data[o + 10] = edge.overlaps
                    p += 1
                }
            }
        }}}}}}
        let found = p - first
        out.pairBodies.removeLast(2 * (pairs - found))
        out.pairData.removeLast(W * (pairs - found))
        let flagBase = out.flags.count - B
        for i in 0..<B { out.flags[flagBase + i] = world.bodies[i].info.y }
        out.pairStarts.append(Int32(first + found))
        out.steps += 1
    }

    /// One edge: separation (negative: overlapping), the normal out of B into A, A's point and B's (world), and how
    /// many probes overlap.
    package struct Edge {
        package var separation: Float
        package var normal: SIMD3<Float>
        package var pa: SIMD3<Float>, pb: SIMD3<Float>
        package var overlaps: Float
    }

    /// From body `x` towards world point `t`: x's surface point nearest t, and y's distance and gradient there
    /// (the normal out of y). Returns (separation, normal out of y, x's point, y's point).
    @inline(__always) static func probe(_ w: PhysicsWorld, _ x: GPUPhysicsBody, _ y: GPUPhysicsBody, towards t: SIMD3<Float>)
        -> (Float, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        let px = PhysicsWorld.Pose(x), py = PhysicsWorld.Pose(y)
        let sx = Int(x.info.x), sy = Int(y.info.x)
        let q = px.toBody(t)
        let onX = px.toWorld(q - w.gradient(shape: sx, q) * w.distance(shape: sx, q))
        let r = py.toBody(onX)
        let d = w.distance(shape: sy, r), n = py.direction(w.gradient(shape: sy, r))
        return (d, n, onX, onX - n * d)
    }

    /// Two bodies: the probe from each towards the other's centre, the smaller separation kept.
    @inline(__always) static func probePair(_ w: PhysicsWorld, _ a: GPUPhysicsBody, _ b: GPUPhysicsBody) -> Edge {
        let xa = PhysicsMath.xyz(a.position), xb = PhysicsMath.xyz(b.position)
        let (d1, n1, pa1, pb1) = probe(w, a, b, towards: xb)   // A's point, B's distance: n1 out of B
        let (d2, n2, pb2, pa2) = probe(w, b, a, towards: xa)   // B's point, A's distance: n2 out of A
        let overlaps = Float((d1 < 0 ? 1 : 0) + (d2 < 0 ? 1 : 0))
        return d1 <= d2 ? Edge(separation: d1, normal: n1, pa: pa1, pb: pb1, overlaps: overlaps)
                        : Edge(separation: d2, normal: -n2, pa: pa2, pb: pb2, overlaps: overlaps)
    }

    /// A body against a static: from the body towards the static's surface point nearest the body's centre.
    @inline(__always) static func probeStatic(_ w: PhysicsWorld, _ a: GPUPhysicsBody, _ s: GPUPhysicsBody) -> Edge {
        let ps = PhysicsWorld.Pose(s), ss = Int(s.info.x)
        let xa = PhysicsMath.xyz(a.position), q = ps.toBody(xa)
        let below = ps.toWorld(q - w.gradient(shape: ss, q) * w.distance(shape: ss, q))
        let (d, n, pa, pb) = probe(w, a, s, towards: below)
        return Edge(separation: d, normal: n, pa: pa, pb: pb, overlaps: d < 0 ? 1 : 0)
    }
}
