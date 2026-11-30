import Foundation
import simd
import EngineCore
import Physics

/// What a seed builds: the training piles of the neural rigid-body surrogate. Deterministic: the same seed (and
/// `far`) gives the same spec, the same world and, stepped, the same bits.
package enum PileKind: String, Codable {
    case drop, spill, stack
}

/// Which shapes a spec's bodies are.
package enum PileMix: String, Codable, CaseIterable {
    /// Boxes, spheres and cylinders: what the networks so far were trained on (the specs of `PileScene.version` 2, bit
    /// for bit).
    case classic
    /// Every kind the colliders have, in equal shares: box, sphere, cylinder, capsule, cone, torus, a convex cell (a
    /// Voronoi cell, as a fracture's pieces are) and a mesh's distance grid (a rock: `PileScene.volumes`' training ones).
    case all
    /// Shapes no training sees, half each: shard cells (a box cut by planes near its middle: wedges and slivers) and
    /// bent lumps (the held-out meshes of `PileScene.volumes`).
    case heldOut
}

package enum PileShape {
    case box(halfExtents: SIMD3<Float>)
    case sphere(radius: Float)
    case cylinder(halfHeight: Float, radius: Float)
    /// Along y, its caps' centres at +-halfLength.
    case capsule(halfLength: Float, radius: Float)
    /// Along y: radius `bottom` at -halfHeight, `top` at +halfHeight.
    case cone(halfHeight: Float, bottom: Float, top: Float)
    /// A ring in the xz plane.
    case torus(major: Float, minor: Float)
    /// A convex polytope (SDFShape's `cell`: inside where n . p <= d for every plane), `lo` and `hi` its corners' box.
    case cell(planes: [SIMD4<Float>], lo: SIMD3<Float>, hi: SIMD3<Float>)
    /// `PileScene.volumes`' grid `index` (a mesh scaled to a bounding radius of 1 about its origin) at `scale`.
    case volume(index: Int, scale: Float)

    /// The radius of a sphere about the shape's origin that holds it.
    package var boundingRadius: Float {
        switch self {
        case .box(let h): return length(h)
        case .sphere(let r): return r
        case .cylinder(let h, let r): return (h * h + r * r).squareRoot()
        case .capsule(let h, let r): return h + r
        case .cone(let h, let b, let t): return (h * h + max(b, t) * max(b, t)).squareRoot()
        case .torus(let major, let minor): return major + minor
        case .cell(_, let lo, let hi): return length(max(abs(lo), abs(hi)))
        case .volume(_, let s): return s
        }
    }

    /// Half the sides of its box along its own axes (about the box's centre).
    package var halfExtents: SIMD3<Float> {
        switch self {
        case .box(let h): return h
        case .sphere(let r): return SIMD3(repeating: r)
        case .cylinder(let h, let r): return SIMD3(r, h, r)
        case .capsule(let h, let r): return SIMD3(r, h + r, r)
        case .cone(let h, let b, let t): return SIMD3(max(b, t), h, max(b, t))
        case .torus(let major, let minor): return SIMD3(major + minor, minor, major + minor)
        case .cell(_, let lo, let hi): return (hi - lo) / 2
        case .volume(let i, let s): return s * (PileScene.volumes.bounds[i].hi - PileScene.volumes.bounds[i].lo) / 2
        }
    }

    /// The kind's name (the spec tool's counts, reports).
    package var kindName: String {
        switch self {
        case .box: return "box"
        case .sphere: return "sphere"
        case .cylinder: return "cylinder"
        case .capsule: return "capsule"
        case .cone: return "cone"
        case .torus: return "torus"
        case .cell: return "cell"
        case .volume: return "volume"
        }
    }

    /// The kinds the networks so far know (box, sphere, cylinder).
    package var learned: Bool {
        switch self {
        case .box, .sphere, .cylinder: return true
        default: return false
        }
    }

    /// Its SDF shape. A volume's names `PileScene.volumes`' grid by its index: a world with one needs those grids
    /// (`PileScene.world` gives them).
    package var sdf: SDFShape {
        switch self {
        case .box(let h): return SDFShape(.box(halfExtents: h))
        case .sphere(let r): return SDFShape(.sphere(radius: r))
        case .cylinder(let h, let r): return SDFShape(.cylinder(halfHeight: h, radius: r))
        case .capsule(let h, let r): return SDFShape(.capsule(halfLength: h, radius: r))
        case .cone(let h, let b, let t): return SDFShape(.cone(halfHeight: h, bottom: b, top: t))
        case .torus(let major, let minor): return SDFShape(.torus(major: major, minor: minor))
        case .cell(let planes, let lo, let hi): return SDFShape(.cell(planes: planes, lo: lo, hi: hi))
        case .volume(let i, let s): return SDFShape([SDFShape.Node(.volume(i), scale: s)])
        }
    }

    /// The shape an SDF shape is, if it is one of these: one primitive at the shape's origin, not turned. (A rounded
    /// box or cylinder counts as a sharp one: the network has seen only sharp ones, and a rounding is a small change of
    /// its contacts.) Nil for anything else (the network knows no other shape).
    package init?(sdf: SDFShape) {
        guard sdf.nodes.count == 1 else { return nil }
        let n = sdf.nodes[0], q = n.rotation.vector
        guard n.op == .union, n.position == .zero, abs(q.w) > 0.99999 else { return nil }
        switch n.primitive {
        case .box(let h, _): self = .box(halfExtents: h)
        case .sphere(let r): self = .sphere(radius: r)
        case .cylinder(let h, let r, _): self = .cylinder(halfHeight: h, radius: r)
        default: return nil
        }
    }
}

package struct PileBody {
    package var shape: PileShape
    package var transform: float4x4
    package var density: Float
    package var friction: Float
    package var restitution: Float
    package var velocity: SIMD3<Float>
    package var spin: SIMD3<Float>
}

package enum PileStatic {
    case plane
    case box(halfExtents: SIMD3<Float>, transform: float4x4)
    /// A tilted slab.
    case ramp(halfExtents: SIMD3<Float>, transform: float4x4)
    /// A box with a sphere cut out of its top.
    case bowl(radius: Float, transform: float4x4)
    case heightfield(lo: SIMD2<Float>, cell: Float, side: SIMD2<Int>, heights: [Float])
    case compound(SDFShape, transform: float4x4)
}

/// A body dragged from step `start` to step `end`, held by `anchor` (its space): the target starts at the held point
/// where the body is then and moves by the displacement of a quadratic spline (`points`, the first at zero).
package struct PileGrabTrack {
    package var body: Int
    package var anchor: SIMD3<Float>
    package var start: Int
    package var end: Int
    package var points: [SIMD3<Float>]

    /// The spline's displacement at `step`.
    package func displacement(step: Int) -> SIMD3<Float> {
        let u = min(max(Float(step - start) / Float(max(end - start, 1)), 0), 1)
        let a = points[0], b = points[1], c = points[2]
        return (1 - u) * (1 - u) * a + 2 * (1 - u) * u * b + u * u * c
    }
}

package enum PileEvent {
    /// Body `body` (a ball, disabled until `step`) is put at `origin` and sent along `direction` at `speed`.
    case shot(step: Int, body: Int, origin: SIMD3<Float>, direction: SIMD3<Float>, speed: Float)
    /// Every body within `radius` of `origin` has its speed changed by up to `push` (m/s) away from it.
    case blast(step: Int, origin: SIMD3<Float>, radius: Float, push: Float)

    package var step: Int {
        switch self {
        case .shot(let s, _, _, _, _): return s
        case .blast(let s, _, _, _): return s
        }
    }
}

package struct PileSpec {
    package var seed: UInt64
    package var kind: PileKind
    /// The pile's bodies; the shots' balls come after them in the world, in the events' order.
    package var bodies: [PileBody]
    package var statics: [PileStatic]
    package var grab: PileGrabTrack?
    package var events: [PileEvent]
    package var far: Bool
    package var mix: PileMix = .classic

    package var shotCount: Int { events.filter { if case .shot = $0 { return true } else { return false } }.count }
    package var blastCount: Int { events.count - shotCount }
}

package enum PileScene {
    /// Bump on any change to what a seed builds (the dataset's shards refuse another).
    package static let version = 2   // (2: episodes keep their kicks)
    /// The steps of an episode.
    package static let episodeSteps = 600

    private static let shotRadiusRange: ClosedRange<Float> = 0.03...0.06
    /// The shots' ball (each shot's: training saw no other): its radius (m), density (kg/m³), friction, restitution.
    package static let shotBall = (radius: shotRadiusRange.lowerBound + 0.5 * (shotRadiusRange.upperBound - shotRadiusRange.lowerBound),
                                   density: Float(1500), friction: Float(0.5), restitution: Float(0.2))

    // MARK: Specs

    /// A pile of `count` bodies: copies of `base`'s bodies (its grab and events dropped, only its plane kept as static) in
    /// tiles on a square grid in x and z, each tile one footprint plus a margin from the next; the last tile is cut short.
    package static func tiled(_ base: PileSpec, count: Int, margin: Float = 5) -> PileSpec {
        var spec = base
        spec.grab = nil
        spec.events = []
        spec.statics = [.plane]
        var reach: Float = 0
        for b in base.bodies {
            let c = b.transform.columns.3
            reach = max(reach, abs(c.x) + b.shape.boundingRadius, abs(c.z) + b.shape.boundingRadius)
        }
        let pitch = 2 * reach + margin
        let tiles = (Double(count) / Double(max(base.bodies.count, 1))).rounded(.up)
        let side = max(Int(tiles.squareRoot().rounded(.up)), 1)
        var bodies: [PileBody] = []
        bodies.reserveCapacity(count)
        var tile = 0
        while bodies.count < count {
            let dx = Float(tile % side) * pitch, dz = Float(tile / side) * pitch
            for var b in base.bodies where bodies.count < count {
                b.transform.columns.3 += SIMD4(dx, 0, dz, 0)
                bodies.append(b)
            }
            tile += 1
        }
        spec.bodies = bodies
        return spec
    }

    /// Seed `seed`'s pile. `mix` picks its bodies' shapes; the rest is drawn as for `classic` (whose specs are those of
    /// version 2, bit for bit), though from where the shapes' draws leave the generator.
    package static func spec(seed: UInt64, far: Bool, mix: PileMix = .classic) -> PileSpec {
        var rng = SplitMix64(seed: seed)
        let kindDraw = rng.next()
        let kind: PileKind = kindDraw < 0.5 ? .drop : (kindDraw < 0.75 ? .spill : .stack)
        let count: Int
        if far {
            count = 600 + rng.int(901)
        } else {
            count = min(max(Int(exp(rng.range(log(16), log(512))).rounded()), 16), 512)
        }

        // Statics: the plane, then 0 to 5 more (a far episode's last is the arch, which a training one never has).
        var statics: [PileStatic] = [.plane]
        let extra = rng.int(6) - (far ? 1 : 0)
        var heightfields = 0
        for _ in 0..<max(extra, 0) {
            let at = SIMD3<Float>(rng.range(-2.5, 2.5), 0, rng.range(-2.5, 2.5))
            let yaw = rng.range(0, 2 * .pi)
            switch rng.int(4) {
            case 0:
                let h = SIMD3<Float>(rng.range(0.3, 1.2), rng.range(0.1, 0.4), rng.range(0.3, 1.2))
                statics.append(.box(halfExtents: h, transform: translate(at + [0, h.y, 0]) * rotate(yaw, [0, 1, 0])))
            case 1:
                let h = SIMD3<Float>(rng.range(1.0, 1.5), 0.08, rng.range(0.6, 1.0))
                let tilt = rng.range(0.17, 0.52)
                let lift = h.x * sin(tilt) + h.y * cos(tilt)
                statics.append(.ramp(halfExtents: h, transform: translate(at + [0, lift, 0]) * rotate(yaw, [0, 1, 0]) * rotate(tilt, [0, 0, 1])))
            case 2:
                let r = rng.range(0.7, 1.2)
                statics.append(.bowl(radius: r, transform: translate(at + [0, 0.35, 0]) * rotate(yaw, [0, 1, 0])))
            default:
                guard heightfields == 0 else { continue }
                heightfields += 1
                let side = 33, cell: Float = 0.25
                let phase = SIMD2<Float>(rng.range(0, 6.28), rng.range(0, 6.28))
                let amp = rng.range(0.05, 0.3), freq = rng.range(0.8, 2.0)
                var heights = [Float]()
                for j in 0..<side {
                    for i in 0..<side {
                        let x = Float(i) * cell - 4, z = Float(j) * cell - 4
                        heights.append(amp * (0.5 + 0.25 * sin(freq * x + phase.x) + 0.25 * sin(freq * z + phase.y)))
                    }
                }
                statics.append(.heightfield(lo: [-4, -4], cell: cell, side: [side, side], heights: heights))
            }
        }
        if far {
            let at = SIMD3<Float>(rng.range(-1.5, 1.5), 0.8, rng.range(-1.5, 1.5))
            let yaw = rng.range(0, 2 * .pi)
            let arch = SDFShape([
                SDFShape.Node(.box(halfExtents: [1.2, 0.8, 0.5])),
                SDFShape.Node(.cylinder(halfHeight: 1, radius: 0.6), .subtract, at: [0, -0.4, 0],
                              rotation: simd_quatf(angle: .pi / 2, axis: [1, 0, 0]))
            ])
            statics.append(.compound(arch, transform: translate(at) * rotate(yaw, [0, 1, 0])))
        }
        let top = staticTop(statics)

        // Bodies.
        func logRange(_ lo: Float, _ hi: Float, _ rng: inout SplitMix64) -> Float { exp(rng.range(log(lo), log(hi))) }
        var shapes: [PileShape] = []
        for _ in 0..<count where mix != .classic {
            shapes.append(mix == .all ? anyShape(&rng) : heldOutShape(&rng))
        }
        for _ in 0..<count where mix == .classic {
            switch rng.int(3) {
            case 0:
                shapes.append(.box(halfExtents: SIMD3(logRange(0.05, 0.6, &rng), logRange(0.05, 0.6, &rng), logRange(0.05, 0.6, &rng)) / 2))
            case 1:
                shapes.append(.sphere(radius: logRange(0.05, 0.6, &rng) / 2))
            default:
                shapes.append(.cylinder(halfHeight: logRange(0.03, 0.4, &rng), radius: logRange(0.05, 0.6, &rng) / 2))
            }
        }
        let radii = shapes.map(\.boundingRadius)
        let mean = radii.reduce(0, +) / Float(count)

        // Columns of bodies stacked above the floor: a pile dropped, a heap spilled (spread outward), a tower or two.
        let columns: Int, cell: Float
        switch kind {
        case .drop:
            cell = max(2.2 * mean, 0.15)
            let n = max(1, Int(7.0 / cell))
            columns = min(n * n, (count + 2) / 3)
        case .spill:
            cell = max(1.6 * mean, 0.12)
            columns = max(1, (count + 7) / 8)
        case .stack:
            // Towers of about a dozen at most (a pile of 512 in three would stand 150 m tall), a grid of them.
            cell = max(3 * mean, 0.4)
            columns = max(1 + rng.int(3), (count + 11) / 12)
        }
        let across = max(1, Int(Float(columns).squareRoot().rounded(.up)))
        var heights = [Float](repeating: top + 0.1, count: columns)
        var bodies: [PileBody] = []
        for i in 0..<count {
            let c = i % columns
            let r = radii[i]
            var x = (Float(c % across) - Float(across - 1) / 2) * cell
            var z = (Float(c / across) - Float(across - 1) / 2) * cell
            let jitter: Float = kind == .stack ? 0.15 * r : 0.3 * cell
            x += rng.range(-jitter, jitter)
            z += rng.range(-jitter, jitter)
            x = min(max(x, -3.8), 3.8)
            z = min(max(z, -3.8), 3.8)
            let y = heights[c] + r
            heights[c] = y + r + 0.02
            let axis = normalize(SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1)) + SIMD3(0, 0.01, 0))
            let angle = kind == .stack ? rng.range(0, 0.15) : rng.range(0, 2 * .pi)
            let density = rng.range(200, 2000), friction = rng.range(0.2, 0.9), restitution = rng.range(0, 0.5)
            var velocity = SIMD3<Float>(rng.range(-0.3, 0.3), rng.range(-0.3, 0), rng.range(-0.3, 0.3))
            var spin = SIMD3<Float>(rng.range(-2, 2), rng.range(-2, 2), rng.range(-2, 2))
            switch kind {
            case .drop: break
            case .spill:
                let a = rng.range(0, 2 * .pi), s = rng.range(0.5, 2.5)
                velocity += SIMD3(cos(a) * s, 0, sin(a) * s)
            case .stack:
                velocity = .zero
                spin = .zero
            }
            bodies.append(PileBody(shape: shapes[i], transform: translate([x, y, z]) * rotate(angle, axis), density: density,
                                   friction: friction, restitution: restitution, velocity: velocity, spin: spin))
        }

        // A grab (20%): a random body along a 3-point spline between steps 120 and 400.
        var grab: PileGrabTrack?
        if rng.next() < 0.2 {
            let body = rng.int(count)
            let start = 120 + rng.int(200)
            let end = min(start + 60 + rng.int(120), 400)
            let a = SIMD3<Float>.zero
            let b = SIMD3(rng.range(-1.2, 1.2), rng.range(0.2, 1), rng.range(-1.2, 1.2))
            let c = SIMD3(rng.range(-1.5, 1.5), rng.range(0.3, 1.2), rng.range(-1.5, 1.5))
            let r = radii[body] * 0.5
            grab = PileGrabTrack(body: body, anchor: SIMD3(rng.range(-r, r), rng.range(-r, r), rng.range(-r, r)),
                                 start: start, end: max(end, start + 30), points: [a, b, c])
        }

        // Shots and blasts (20%): 1 to 3.
        var events: [PileEvent] = []
        if rng.next() < 0.2 {
            var shots = 0
            for _ in 0..<(1 + rng.int(3)) {
                let step = 60 + rng.int(440)
                if rng.next() < 0.5 {
                    let a = rng.range(0, 2 * .pi), ring = rng.range(2.5, 3.5)
                    let origin = SIMD3(cos(a) * ring, rng.range(0.5, 2), sin(a) * ring)
                    let aim = SIMD3(rng.range(-1, 1), rng.range(0.3, 1), rng.range(-1, 1))
                    events.append(.shot(step: step, body: count + shots, origin: origin, direction: normalize(aim - origin),
                                        speed: rng.range(8, 20)))
                    shots += 1
                } else {
                    let origin = SIMD3(rng.range(-1.5, 1.5), rng.range(0.1, 1), rng.range(-1.5, 1.5))
                    events.append(.blast(step: step, origin: origin, radius: rng.range(1, 2), push: rng.range(3, 8)))
                }
            }
            events.sort { $0.step < $1.step }
            // The balls follow the events' order.
            var k = 0
            events = events.map { e in
                if case .shot(let s, _, let o, let d, let v) = e {
                    defer { k += 1 }
                    return .shot(step: s, body: count + k, origin: o, direction: d, speed: v)
                }
                return e
            }
        }
        return PileSpec(seed: seed, kind: kind, bodies: bodies, statics: statics, grab: grab, events: events, far: far, mix: mix)
    }

    /// How high the statics reach (the bodies start above it).
    private static func staticTop(_ statics: [PileStatic]) -> Float {
        var top: Float = 0
        for s in statics {
            switch s {
            case .plane: break
            case .box(let h, _): top = max(top, 2 * h.y + 0.1)
            case .ramp(let h, _): top = max(top, 2 * h.x * 0.5 + 0.2)
            case .bowl: top = max(top, 0.8)
            case .heightfield(_, _, _, let heights): top = max(top, (heights.max() ?? 0) + 0.1)
            case .compound: top = max(top, 1.7)
            }
        }
        return top
    }

    // MARK: Worlds

    /// The finished world (the shots' balls are in it disabled, after the pile's bodies).
    package static func world(_ spec: PileSpec) -> PhysicsWorld {
        let w = PhysicsWorld(substeps: 16)
        if spec.bodies.contains(where: { if case .volume = $0.shape { return true } else { return false } }) {
            w.setVolumes(volumes.grids)
        }
        var id = 1_000_000   // (each shape its own id: the world keeps shapes by it)
        for s in spec.statics {
            switch s {
            case .plane:
                w.addPlane(point: .zero, normal: [0, 1, 0])
            case .box(let h, let t), .ramp(let h, let t):
                w.addStatic(sdf: id, SDFShape(.box(halfExtents: h)), transform: t, friction: 0.6, restitution: 0.2)
            case .bowl(let r, let t):
                let bowl = SDFShape([
                    SDFShape.Node(.box(halfExtents: [1.1 * r, 0.35, 1.1 * r])),
                    SDFShape.Node(.sphere(radius: r), .subtract, at: [0, 0.35 + 0.5 * r, 0])
                ])
                w.addStatic(sdf: id, bowl, transform: t, friction: 0.6, restitution: 0.2)
            case .heightfield(let lo, let cell, let side, let heights):
                w.addStaticHeightfield(lo: lo, cell: cell, side: side, heights: heights)
            case .compound(let shape, let t):
                w.addStatic(sdf: id, shape, transform: t, friction: 0.6, restitution: 0.2)
            }
            id += 1
        }
        for (i, b) in spec.bodies.enumerated() {
            w.addBody(sdf: i, b.shape.sdf, transform: b.transform, instance: i, density: b.density, friction: b.friction,
                      restitution: b.restitution, velocity: b.velocity, spin: b.spin)
        }
        for e in spec.events {
            guard case .shot(_, let body, let origin, _, _) = e else { continue }
            let k = w.addBody(sdf: body, SDFShape(.sphere(radius: shotBall.radius)), transform: translate(origin), instance: body,
                              density: shotBall.density, friction: shotBall.friction, restitution: shotBall.restitution)
            w.bodies[k].info.y |= PhysicsWorld.disabledBit
        }
        w.finish()
        return w
    }

    // MARK: Commands

    /// Step `step`'s inputs, before the step: the grab's target (held from its start to its end), and the shots and
    /// blasts that fall on it, by changing velocities as `PhysicsWorld.launch` and `blast` do (a world's commands need
    /// fractured objects, which a pile hasn't).
    package static func apply(_ spec: PileSpec, step: Int, to world: PhysicsWorld) {
        if let g = spec.grab {
            if step == g.start {
                let b = world.bodies[g.body]
                let held = SIMD3(b.position.x, b.position.y, b.position.z) + PhysicsMath.qrot(b.rotation, g.anchor)
                world.grab = GPUPhysicsGrab(target: SIMD4(held, 1), anchor: SIMD4(g.anchor, 0), body: UInt32(g.body))
            } else if step > g.start && step < g.end {
                // (the target's own last place plus the spline's move: the grab's row holds the start)
                let move = g.displacement(step: step) - g.displacement(step: step - 1)
                world.grab.target += SIMD4(move, 0)
            } else if step == g.end {
                world.grab.target.w = 0
            }
        }
        for e in spec.events where e.step == step {
            switch e {
            case .shot(_, let body, let origin, let direction, let speed):
                var b = world.bodies[body]
                b.info.y &= ~(PhysicsWorld.disabledBit | PhysicsWorld.asleep)
                b.position = SIMD4(origin, b.position.w)
                b.prevPosition = SIMD4(origin, 0)
                b.prevRotation = b.rotation
                b.velocity = SIMD4(direction * speed, b.velocity.w)
                b.angular = SIMD4(.zero, b.angular.w)
                world.bodies[body] = b
            case .blast(_, let origin, let radius, let push):
                for i in world.bodies.indices {
                    var b = world.bodies[i]
                    guard b.info.y & (PhysicsWorld.disabledBit | PhysicsWorld.kinematicBit) == 0, b.position.w > 0 else { continue }
                    let away = SIMD3(b.position.x, b.position.y, b.position.z) - origin, d = length(away)
                    let reach = b.invInertia.w * 0.5
                    guard d < radius + reach else { continue }
                    let f = max(1 - max(d - reach, 0) / radius, 0)
                    let dir = PhysicsMath.direction(away / max(d, 1e-4) + SIMD3(0, 0.35, 0))
                    let dv = push * f
                    guard dv > 0 else { continue }
                    b.info.y &= ~PhysicsWorld.asleep
                    b.prevPosition.w = 0
                    b.velocity = SIMD4(SIMD3(b.velocity.x, b.velocity.y, b.velocity.z) + dir * dv, b.velocity.w)
                    world.bodies[i] = b
                }
            }
        }
    }
}
