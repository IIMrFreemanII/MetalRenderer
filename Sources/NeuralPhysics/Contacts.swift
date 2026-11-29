import Foundation
import simd
import EngineCore
import Physics

/// An episode's contacts, step by step, as the solver found them at each step's start (`PhysicsWorld.beginStep`):
/// what the learned stepper's edges are made of. They aren't in the episode (they'd take about twice its room); they
/// are found again from its rows by the same code the runtime runs (`find`), which ContactsTests checks against the
/// live solver's, bit for bit.
///
/// A pair is listed once, by its owner (the lower body of two, or the body against a static), with its deepest
/// contact.
package struct StepContacts {
    /// Per pair: separation (m, negative when they overlap), normal (world, out of B into A), A's contact point and
    /// B's (world), the pair's contact count.
    package static let pairWidth = 11

    /// T: the steps (rows 0..<T of the episode).
    package var steps: Int
    package var bodyCount: Int
    /// [T + 1]: step t's pairs are `pairStarts[t] ..< pairStarts[t + 1]`.
    package var pairStarts: [Int32] = [0]
    /// [P x 2]: A (a body), B (a body, or -1 - k for static collider k).
    package var pairBodies: [Int32] = []
    /// [P x pairWidth].
    package var pairData: [Float] = []
    /// [T x B]: each body's `info.y` after the step's waking: who moves this step (`PhysicsWorld.moves`).
    package var flags: [UInt32] = []

    package init(steps: Int = 0, bodyCount: Int) {
        self.steps = steps
        self.bodyCount = bodyCount
    }

    /// Takes the world's contacts and flags as `beginStep` left them, as step `steps`'s (then counts it).
    package mutating func append(_ world: PhysicsWorld) {
        precondition(world.bodies.count == bodyCount)
        let B = bodyCount, first = pairBodies.count / 2
        var bound = 0   // (each owned entry with contacts is one pair at most)
        world.pairCounts.withUnsafeBufferPointer { counts in for i in 0..<B { bound += Int(counts[i]) } }
        pairBodies.append(contentsOf: repeatElement(0, count: 2 * bound))
        pairData.append(contentsOf: repeatElement(0, count: StepContacts.pairWidth * bound))
        flags.append(contentsOf: repeatElement(0, count: B))
        let maxPairs = PhysicsWorld.maxPairs, maxContacts = PhysicsWorld.maxContacts, staticBit = PhysicsWorld.staticBit
        let flagBase = flags.count - B
        var found = 0
        world.bodies.withUnsafeBufferPointer { bodies in
        world.statics.withUnsafeBufferPointer { statics in
        world.pairs.withUnsafeBufferPointer { pairs in
        world.pairCounts.withUnsafeBufferPointer { counts in
        world.contacts.withUnsafeBufferPointer { contacts in
        pairBodies.withUnsafeMutableBufferPointer { pairBodies in
        pairData.withUnsafeMutableBufferPointer { pairData in
        flags.withUnsafeMutableBufferPointer { flags in
            found = StepContacts.collect(bodies, statics, pairs, counts, contacts, maxPairs: maxPairs, maxContacts: maxContacts,
                                         staticBit: staticBit, into: pairBodies, pairData, from: first)
            for i in 0..<B { flags[flagBase + i] = bodies[i].info.y }
        }}}}}}}}
        pairBodies.removeLast(2 * (bound - found))
        pairData.removeLast(StepContacts.pairWidth * (bound - found))
        pairStarts.append(Int32(first + found))
        steps += 1
    }

    /// The owned pairs with contacts, body by body, each with its deepest contact, written as pairs `first`... of
    /// `pairBodies` and `pairData`; returns how many. (Its loop is in Tools/perf/hot-functions.txt: the app's stepper
    /// runs it every step. The contact points as `PhysicsWorld.points` finds them, in the same order of operations, so
    /// the bits are the same: ContactsTests.)
    static func collect(_ bodies: UnsafeBufferPointer<GPUPhysicsBody>, _ statics: UnsafeBufferPointer<GPUPhysicsBody>,
                        _ pairs: UnsafeBufferPointer<GPUPhysicsPair>, _ counts: UnsafeBufferPointer<UInt32>,
                        _ contacts: UnsafeBufferPointer<GPUPhysicsContact>, maxPairs: Int, maxContacts: Int, staticBit: UInt32,
                        into pairBodies: UnsafeMutableBufferPointer<Int32>, _ pairData: UnsafeMutableBufferPointer<Float>,
                        from first: Int) -> Int {
        let W = pairWidth
        var p = first
        for i in 0..<bodies.count {
            let a = bodies[i]
            for m in 0..<Int(counts[i]) {
                let e = i * maxPairs + m
                let pair = pairs[e]
                guard pair.link == UInt32(e), pair.contacts > 0 else { continue }   // (the owner's entry, with contacts)
                let isStatic = pair.partner & staticBit != 0
                let b = isStatic ? statics[Int(pair.partner & ~staticBit)] : bodies[Int(pair.partner)]
                var deepest = 0
                for k in 1..<Int(pair.contacts) where contacts[e * maxContacts + k].normal.w < contacts[e * maxContacts + deepest].normal.w {
                    deepest = k
                }
                let c = contacts[e * maxContacts + deepest]
                let n = dropW(c.normal)
                let ra = quatRotate(a.rotation, dropW(c.anchorA)) - n * c.anchorA.w
                let rb = quatRotate(b.rotation, dropW(c.anchorB)) + n * c.anchorB.w
                let pa = dropW(a.position) + ra, pb = dropW(b.position) + rb
                pairBodies[2 * p] = Int32(i)
                pairBodies[2 * p + 1] = isStatic ? -1 - Int32(pair.partner & ~staticBit) : Int32(pair.partner)
                let o = p * W
                pairData[o] = c.normal.w; pairData[o + 1] = c.normal.x; pairData[o + 2] = c.normal.y; pairData[o + 3] = c.normal.z
                pairData[o + 4] = pa.x; pairData[o + 5] = pa.y; pairData[o + 6] = pa.z
                pairData[o + 7] = pb.x; pairData[o + 8] = pb.y; pairData[o + 9] = pb.z
                pairData[o + 10] = Float(pair.contacts)
                p += 1
            }
        }
        return p - first
    }

    /// Loads row `t` of `episode` into `world` (built from the episode's spec): the bodies' poses, velocities and
    /// flags, and the grab.
    package static func load(_ episode: Episode, row t: Int, into world: PhysicsWorld) {
        precondition(world.bodies.count == episode.bodyCount)
        for i in 0..<episode.bodyCount {
            let s = episode.stateIndex(t, i)
            let x = episode.state
            var b = world.bodies[i]
            b.position = SIMD4(x[s], x[s + 1], x[s + 2], b.position.w)
            b.rotation = SIMD4(x[s + 3], x[s + 4], x[s + 5], x[s + 6])
            b.velocity = SIMD4(x[s + 7], x[s + 8], x[s + 9], b.velocity.w)
            b.angular = SIMD4(x[s + 10], x[s + 11], x[s + 12], b.angular.w)
            b.info.y = episode.flags[t * episode.bodyCount + i]
            world.bodies[i] = b
        }
        let g = t * Episode.grabWidth
        let r = episode.grab
        world.grab = GPUPhysicsGrab(target: SIMD4(r[g], r[g + 1], r[g + 2], r[g + 3]), anchor: SIMD4(r[g + 4], r[g + 5], r[g + 6], 0),
                                    body: UInt32(r[g + 7]))
    }

    /// The episode's contacts, found again: its spec's world given each row in turn, and the step's start run on it.
    package static func find(_ spec: PileSpec, _ episode: Episode) -> StepContacts {
        let world = PileScene.world(spec)
        var out = StepContacts(bodyCount: episode.bodyCount)
        for t in 0..<episode.steps {
            load(episode, row: t, into: world)
            PhysicsPool.shared.run { _ = world.beginStep() }
            out.append(world)
        }
        return out
    }

    /// The same bits.
    package func sameBits(as o: StepContacts) -> Bool {
        steps == o.steps && bodyCount == o.bodyCount && pairStarts == o.pairStarts && pairBodies == o.pairBodies && flags == o.flags
            && pairData.count == o.pairData.count && zip(pairData, o.pairData).allSatisfy { $0.bitPattern == $1.bitPattern }
    }
}

/// The solver as a stepper that also keeps each step's contacts as it finds them (the check of `StepContacts.find`).
package final class ContactRecorder: RigidBodyStepper {
    package var contacts: StepContacts
    package init(bodyCount: Int) { contacts = StepContacts(bodyCount: bodyCount) }
    package func step(_ world: PhysicsWorld, _ p: GPUPhysicsParams) {
        contacts.append(world)
        world.solveSubsteps(p)
    }
    package func reset(_ world: PhysicsWorld) { contacts = StepContacts(bodyCount: contacts.bodyCount) }
}
