import EngineCore
import Foundation
import simd

/// Rigid bodies that are SDF shapes (SDFShapes.swift), falling, sliding, rolling and stacking against each other and
/// against static colliders: XPBD with small substeps (Müller et al. 2020, Macklin et al. 2019). And particles: small
/// balls that pile up against each other and that the bodies and the static colliders push about (they don't push
/// the bodies back), as in Macklin et al. 2014's unified particles, in the same substeps.
///
/// A step (1/60 s) finds what may touch (a hash grid over the bodies' bounding spheres; every static collider whose
/// box a body's sphere meets), then each pair's contacts (PhysicsCollide.swift), then runs `substeps` substeps: move
/// every body by its velocity, push the contacts apart and hold them by static friction, take the velocities from how
/// far the bodies went, then apply dynamic friction, restitution and rolling and spinning resistance. The contacts are
/// found again every `contactRefresh` substeps (a turning body's go stale), and solved Gauss-Seidel, a colour of pairs
/// at a time: no two pairs of a colour share a body, so the GPU (Shaders/Physics.metal) solves a colour's at once and
/// gets the same numbers. Nothing adds floats atomically, so a run is the same every time. Bodies that have barely
/// moved for half a second, and whose neighbours have settled too, sleep until something moving touches them.
///
/// Joints (a ragdoll's) hold two bodies' anchors together and keep how they turn about each other within limits, a
/// colour of joints at a time after the contacts (Müller et al. 2020's positional and angular constraints). Two bodies
/// a joint joins don't collide, and a ragdoll's bodies sleep and wake together.
///
/// Time: `advance(to:)` takes the scene's animation time (so Pause and Time scale apply) and steps until the
/// simulation is no more than a step behind it. Going back in time replays from the start, so any time's state is
/// the same however it was reached (a benchmark's stills start at 5 s).
package final class PhysicsWorld {
    package static let staticBit: UInt32 = 0x8000_0000
    package static let none: UInt32 = ~0
    /// info.y flags: a body's, and a particle's. A kinematic body's column in the pose table is in its flags above
    /// bit 8 (PhysicsFlesh.swift).
    package static let asleep: UInt32 = 1
    package static let kinematicBit: UInt32 = 2
    /// A disabled body neither moves, collides nor shows (a fractured object's piece before its parent breaks, a shot
    /// not yet fired: Physics+Fracture.swift); a piece of a fractured object (it has a fracture node and welds); one
    /// held by the ground until it comes free (its inverse mass 0 meanwhile).
    package static let disabledBit: UInt32 = 4
    package static let pieceBit: UInt32 = 8
    package static let anchoredBit: UInt32 = 16
    package static let clothBit: UInt32 = 1
    package static let softBit: UInt32 = 2
    package static let skinBit: UInt32 = 4
    /// How many pairs a body may be in (more are dropped: statics and the lowest bodies stay) and contacts a pair may have.
    package static let maxPairs = 16
    package static let maxContacts = PhysicsManifold.capacity
    /// Rounds of colouring a step's pairs (Jones-Plassmann) before the rest are solved one after another (their
    /// GPUPhysicsPair.pad), and the most colours there can be (a pair shares its bodies with 30 others at most).
    package static let maxRounds = 64
    package static let maxColours = 32
    package static let leftover: UInt32 = 0xFFFF_FFFE
    /// GPUPhysicsPair.pad from `link` with fractured objects: only one of the pair's bodies lists it (PhysicsCPU.link).
    package static let oneSided: UInt32 = 0xFFFF_FFFD
    /// ...and a pair neither of whose bodies moves this step, with fractured objects (`idle`): no colour, and the
    /// colouring's rounds pass it by.
    package static let idlePair: UInt32 = 0xFFFF_FFFC
    /// The contacts are found again every this many substeps.
    package static let contactRefresh = 4
    package static let stepLength: Float = 1.0 / 60
    package static let topSpeed: Float = 30
    /// A body's sphere reaches as far as it goes in a step at up to this speed (faster ones lean on the substeps):
    /// what keeps the grid's cells small enough that a dense pile doesn't put dozens of bodies in each.
    package static let cellSpeed: Float = 10
    package static let margin: Float = 0.01
    /// The fastest an overlap is pushed apart (m/s).
    package static let pushSpeed: Float = 3
    /// A particle keeps its nearest `maxNeighbours` particles and lowest `maxColliders` colliders (statics first).
    package static let maxNeighbours = 16
    package static let maxColliders = 8
    /// A particle's reach allows for this speed (m/s): what its grid's cells are sized for.
    package static let particleSpeed: Float = 2
    /// How fast the air slows a cloth's vertices (1/s): without it a hanging cloth swings on and on.
    package static let clothDrag: Float = 2
    /// A held body's anchor goes this fraction of the way to the target each substep, and the body's velocities fade
    /// at this rate (1/s) so that it doesn't swing about the cursor.
    package static let holdPull: Float = 0.03
    package static let holdDamping: Float = 8
    /// A particle in a heap going slower than this (m/s) over a substep stays put.
    package static let particleRest: Float = 0.1
    /// How far ahead of a rolling body's contact the floor pushes back, and how wide a contact is against spinning on
    /// the spot (m): what brings a ball, a cone or a lying cylinder to a stop (without them they roll on for ever).
    package static let rollingResistance: Float = 0.004
    package static let spinningResistance: Float = 0.02
    /// A body is still while its turning moves its mass slower than this (m/s: its turn rate x its radius of gyration
    /// about the turn, at most `gyration`): 0.13 rad/s for a body 15 cm or more about it, more for a thin limb turning
    /// about its length (a ragdoll's forearm jittered at 0.27 rad/s about it, 1 cm/s at its surface, and never slept;
    /// at 0.08 rad/s, 1.2 cm/s, a pile of 24 ragdolls took 48 s to sleep).
    package static let sleepTurn: Float = 0.02
    /// ...and a body wakes what it touches while its turning moves its mass faster than this (0.27 rad/s at 15 cm).
    package static let wakeTurn: Float = 0.04
    package static let gyration: Float = 0.15
    /// With fractured objects, rubble (a piece more than `fallen` m from where it began: what came down, welded or
    /// not) wakes for a hit, its partner going at `rubbleWake` x the wake speed or turn over a step, or for a partner
    /// that moves on (`PhysicsWorld.rubbleStirs`); a structure still standing, or sagging on its way down, as before.
    package static let fallen: Float = 0.5
    package static let rubbleWake: Float = 10
    /// The most colours a body's joints can take (a body in more joints than this is refused).
    package static let maxJointColours = 16
    /// Passes over the joints a substep: one leaves a whipping chain's anchors 2.5 mm apart, two 0.55 mm.
    package static let jointIterations = 2

    package var gravity = SIMD3<Float>(0, -9.81, 0)
    package let substeps: Int

    /// What the shapes are made of: their distances and samples (PhysicsCollide.swift).
    package private(set) var shapes: [GPUPhysicsShape] = [] { didSet { shapeTable = nil; shapeView = nil } }
    private(set) var samples: [SIMD4<Float>] = [] { didSet { shapeTable = nil; shapeView = nil } }
    private(set) var sdfShapes: [SDFShape] = [] { didSet { shapeTable = nil; shapeView = nil } }
    private(set) var sdfVolumes: [SDFVolume] = [] { didSet { shapeTable = nil; shapeView = nil } }
    /// The shapes' surface samples (shape s's: `shapes[s].info.y` on, `.z` of them; xyz in its body's space, w the
    /// sample sphere's radius) and the distance grids its volume shapes name: for tools that export them.
    package var shapeSamples: [SIMD4<Float>] { samples }
    package var volumes: [SDFVolume] { sdfVolumes }
    /// The shapes above as the steps read them (PhysicsCollide.swift: shapeData), made when they are first asked for.
    package var shapeTable: PhysicsShapeTable?
    package var shapeView: PhysicsShapes?
    private var shapeOf: [Int: Int] = [:]   // SDF shape -> its physics shape
    private var massOf: [Int: (volume: Float, moments: SIMD3<Float>)] = [:]

    /// The state (dynamic bodies, then the static colliders and their world boxes), as the GPU has it.
    package var bodies: [GPUPhysicsBody] = []
    package private(set) var statics: [GPUPhysicsBody] = []
    package private(set) var staticBounds: [AABB] = [] { didSet { staticsVersion &+= 1 } }
    /// One more each time a static collider is added or a heightfield's box changes (the broad phase's memo).
    private(set) var staticsVersion = 0
    /// The statics that are heightfields (a terrain's sectors), in the order they were added.
    private(set) var heightfields: [Int] = []
    /// The state at the start (what a replay starts from).
    private(set) var initialBodies: [GPUPhysicsBody] = []
    /// Per body, `maxPairs` entries (`pairCounts` of them used), and per entry `maxContacts` contacts.
    package var pairs: [GPUPhysicsPair] = []
    package var pairCounts: [UInt32] = []
    package var contacts: [GPUPhysicsContact] = []
    /// This step's owned pairs with contacts, by colour (PhysicsCPU.colourPairs), and where each colour starts; the
    /// last colour is what the rounds left, solved one pair after another.
    package var pairOrder: [UInt32] = []
    package var pairColourStarts: [UInt32] = [0]
    /// Those pairs in entry order (the refreshes': PhysicsCPU.narrowPhase).
    package var pairEntries: [Int32] = []
    /// The colouring's candidates' neighbours (PhysicsCPU.colourPairs): 2 x `maxPairs` places each, how many used.
    package var pairAdjacent: [Int32] = [], pairNeighbours: [UInt8] = []
    /// `pairOrder`'s pairs in the order PhysicsCPU.eachColour hands them out (by depth: how many pairs it waits on in
    /// a row at most), per pair there the chunks it waits on (-1: none), and each chunk's done flag (= `pairPass` once
    /// it is done in the pass that is going on; `PhysicsCPU.flagStride` apart).
    package var pairSchedule: [Int32] = []
    package var pairWaits: [SIMD2<Int32>] = []
    package var pairDone: [Int32] = []
    package var pairPass: Int32 = 0

    /// The body the mouse holds, if any (`target.w` = 1), which the substeps pull to the target; the GPU takes a copy
    /// each frame (PhysicsGPU.setGrab).
    package var grab = GPUPhysicsGrab()
    /// What steps the bodies in place of the substeps (PhysicsStepper.swift; set with `use`): nil, the solver.
    package internal(set) var stepper: RigidBodyStepper?
    /// What steps the bodies in place of the substeps when the GPU steps them (PhysicsStepper.swift; set with `useOnGPU`).
    package internal(set) var gpuStepper: GPURigidBodyStepper?
    /// The poses the bodies were last drawn with when the GPU steps them (its snapshot, a position and a rotation per
    /// body): what picking sees. Empty when the CPU steps them (then `bodies` are).
    package var drawnPoses: [SIMD4<Float>] = []

    /// The particles, their start, and per particle its neighbours and the colliders it may touch this step.
    package var particles: [GPUPhysicsParticle] = []
    private(set) var initialParticles: [GPUPhysicsParticle] = []
    package var neighbours: [UInt32] = []
    package var neighbourCounts: [UInt32] = []
    package var colliders: [UInt32] = []
    package var colliderCounts: [UInt32] = []
    /// The cloths' distance constraints, by colour (no two of a colour share a vertex: each colour is solved at once,
    /// one after the other, Gauss-Seidel), and where each colour starts (`colours + 1` entries).
    private(set) var constraints: [GPUPhysicsConstraint] = []
    private(set) var colourStarts: [UInt32] = [0]
    /// Each cloth: its first particle, its grid, and its first vertex in the scene's vertex buffer.
    package struct Cloth {
        package var first: Int
        package var columns: Int
        package var rows: Int
        package var vertexBase: Int
    }
    package private(set) var cloths: [Cloth] = []
    /// For the GPU: per cloth its first particle, columns, rows and first vertex, then its last frame's vertices'
    /// offset (Scene.finishDeforming), as MSL PhysicsCloth has them.
    package func clothTable(prevOffsets: [UInt32]) -> [SIMD4<UInt32>] {
        zip(cloths, prevOffsets).flatMap { c, prev -> [SIMD4<UInt32>] in
            [SIMD4<UInt32>(UInt32(c.first), UInt32(c.columns), UInt32(c.rows), UInt32(c.vertexBase)), SIMD4<UInt32>(prev, 0, 0, 0)]
        }
    }
    package var unsortedConstraints: [GPUPhysicsConstraint] = []

    /// The joints by colour (no two of a colour share a body), and where each colour starts (`colours + 1` entries).
    package private(set) var joints: [GPUPhysicsJoint] = []
    private(set) var jointStarts: [UInt32] = [0]
    private var unsortedJoints: [GPUPhysicsJoint] = []
    /// Each ragdoll's bodies (first, count): they sleep and wake together.
    private(set) var ragdolls: [SIMD2<UInt32>] = []

    /// Soft bodies (PhysicsSoft.swift): their tets by colour (no two of a colour share a particle) and where each
    /// colour starts (`colours + 1` entries), their drawn vertices, where each is in the tets it follows, and the
    /// triangles around each (SoftModel.rings, by their places in the scene's vertex buffer), and each body's particles
    /// (first, count). Their particles are among `particles`, their links among `constraints`.
    private(set) var tets: [GPUPhysicsTet] = []
    private(set) var tetStarts: [UInt32] = [0]
    package var unsortedTets: [GPUPhysicsTet] = []
    package var softVertices: [GPUSoftVertex] = []
    package var softEmbeds: [GPUSoftEmbed] = []
    package var softRings: [SIMD2<UInt32>] = []
    package var softBodies: [SIMD2<UInt32>] = []
    /// The cars' drawn panels (Physics+Cars addCarSurface): each one's car, its first soft vertex, how many, its soft
    /// body (Scene.softMeshes' index).
    package var carSurfaces: [SIMD4<Int32>] = []

    /// Hair (PhysicsHair.swift): the guide strands and their vertices (and the vertices' start), the groups of strands
    /// drawn around them, and the breeze.
    package var hairStrands: [GPUHairStrand] = []
    package var hairVertices: [GPUHairVertex] = []
    private(set) var initialHairVertices: [GPUHairVertex] = []
    package var hairGroups: [GPUHairGroup] = []
    package var wind = SIMD4<Float>()

    /// Flesh (PhysicsFlesh.swift): the kinematic bodies' poses, a row of `kinematicColumns` (position, rotation) per
    /// step, repeating after `kinematicRows`; the muscles and how active each is now; the particles held to bones; the
    /// muscles' tets' fibres; the skin's holds on the flesh (PhysicsSkin.swift).
    package var kinematicTable: [SIMD4<Float>] = []
    private(set) var kinematicColumns = 0
    package var kinematicRows: Int { kinematicColumns == 0 ? 0 : kinematicTable.count / (2 * kinematicColumns) }
    package var muscles: [GPUMuscle] = []
    package var activations: [Float] = []
    package var pins: [GPUFleshPin] = []
    package var fibres: [GPUFleshFibre] = []
    package var skinAttachments: [GPUSkinAttach] = []

    /// Liquids (PhysicsFluid.swift), if there are any.
    package var fluid: FluidWorld?

    /// Fractured objects (Physics+Fracture.swift): per body its node (all bodies, once one object is fractured), the
    /// welds (and as they start), per body its welds' (partner, weld) sorted by partner from `weldStarts[i]`, per body
    /// what the step did to it, and the shots and blasts, kept across replays.
    package var fractureNodes: [GPUFractureNode] = []
    package var welds: [GPUFractureWeld] = []
    private(set) var initialWelds: [GPUFractureWeld] = []
    private(set) var weldStarts: [UInt32] = [0]
    private(set) var weldList: [SIMD2<UInt32>] = []
    package var fractureState: [GPUFractureState] = []
    /// A flag a body for the CPU step's stages (PhysicsCPU+Broad.swift: who wakes, who sleeps, who came free), kept.
    package var wakeFlags: [UInt8] = []
    /// With fractured objects: each body's pose when its still time began (position, rotation; `settle`), and how
    /// fast its mass went over the last step (x: its move, y: its turn x its radius of gyration, each over the step;
    /// z: 1 if it left where its still time began soon after it began, w: 1 if it left it at all; what wakes a sleeper
    /// it touches: `wake`), kept.
    package var sleepAnchors: [SIMD8<Float>] = []
    package var stepMotion: [SIMD4<Float>] = []
    /// With fractured objects stepped here: where pieces broke, for the dust (the GPU's steps write PhysicsGPU.breakRing
    /// instead; the renderer copies these into a ring of its own, Renderer.cpuBreakRing): the latest `breakLogLength`,
    /// each one's step, and how many there have been since the start.
    package var breakLog: [GPUBreakEvent] = []
    package var breakSteps: [Int] = []
    package var breakTotal = 0
    package static let breakLogLength = 1024
    /// The particles as a substep's Jacobi pass found them (solveParticles), kept.
    package var particleSnapshot: [GPUPhysicsParticle] = []
    /// The broad phases' cells of the bodies and of the particles (PhysicsCellGrid), kept.
    package var bodyCells = PhysicsCellGrid(), particleCells = PhysicsCellGrid()
    /// The bodies a substep may move (listMoving), kept.
    package var movingBodies: [Int32] = []
    /// The bodies too big for the broad phase's grid this step (broadPhase).
    package var bigBodies: [Int32] = []
    /// The narrow phase's memo (NarrowMemo): an entry's partner its contacts were found with at the last step's start
    /// (`none`: not kept), how many; each body then, as the narrow phase reads it, and whether it is so now; the
    /// shapes' build they were found on (`shapeEpoch`, one more each time shapeData makes them).
    package var narrowPartners: [UInt32] = [], narrowCounts: [UInt32] = []
    package var narrowSeen: [SIMD16<UInt32>] = [], narrowChanged: [UInt8] = []
    package var narrowEpoch = -1, shapeEpoch = 0
    /// The broad phase's copies, made each step (PhysicsCPU.broadPhase): per grid item its body's position and reach,
    /// and with fractured objects per body its box in the world.
    package var broadItems: [SIMD4<Float>] = [], broadFrames: [PhysicsBoxFrame] = []
    /// Per entry, its partner's key as the broad phase kept it (a distance squared, or a gap: PhysicsCPU.consider).
    package var broadKeys: [Float] = []
    /// Per body (then per static), where its samples' world points start in `sampleWorld`, the points, and whether they
    /// are this narrow phase's (SampleCache: 2 x `sampleEpoch` + 1 once they are; 2 x it while a thread works them out).
    package var sampleStarts: [Int32] = [], sampleWorld: [SIMD3<Float>] = [], sampleStates: [Int] = []
    package var sampleEpoch = 0
    /// The broad phase's memo (broadPhase, BroadMemo): each body as the broad phase read it at the last step, and
    /// whether it is so now; the bodies that aren't, in a grid of their own (the step's levels) and those too big for
    /// it; the shapes' build, the statics' and the parameters the partners were found with (`broadEpoch` -1: none).
    package var broadSeen: [SIMD16<UInt32>] = [], broadChanged: [UInt8] = []
    package var changedCells = PhysicsCellGrid(), changedBodies: [Int32] = [], changedBigs: [Int32] = []
    package var broadEpoch = -1, broadStatics = 0, broadParams = SIMD4<Float>()
    /// With fractured objects, each shape's box in its body's space (centre, half extents; two per shape): the broad
    /// phase's test (PhysicsWorld.boxGap). A heap's flat pieces have spheres far bigger than they are, and more of
    /// them overlap than a body keeps partners.
    package var shapeBoxes: [SIMD4<Float>] = []
    package var fractureCommands: [GPUFractureCommand] = []
    /// The CPU's index of them (beginFractureStep): their indices by start step (in the order added among those of a
    /// step), the most steps one lasts, and a step's live ones (scratch). A step looks at the few that may be live, not
    /// at every command of a session (a machine gun adds a dozen a second).
    package var commandOrder: [Int32] = []
    package var longestCommand: UInt32 = 1
    package var liveCommands: [Int32] = []
    /// The demolition scene's rockets in flight, blasts going on and walker (Physics+Demolition.swift).
    package var demolition = DemolitionState()
    /// Cars (Physics+Cars.swift): their beams, wheels, tuning and input; their nodes are among `particles`.
    package var carSystem = CarSystem()
    /// Welded pairs neither of whose bodies moves left out of the colouring (PhysicsWorld.idle): the demolition
    /// scene's office, every block welded to its neighbours and asleep, would otherwise solve 10,000 of them each
    /// substep for nothing. (Off elsewhere: the colours, and so the numbers, stay as they were.)
    package var idleWelds = false
    /// Welds that give way go loose before they break (Physics+LooseJoints.swift): nil, at once. And the step's loose
    /// ones in their colours (`gatherLooseLinks`), where each colour's run starts (`linkColours` + 2 of them: the
    /// colours, those no colour took, the end), and per body the colours its links took (between steps all 0).
    package var looseJoints: LooseJoints?
    package var looseLinks: [UInt32] = []
    package var looseStarts = [UInt32](repeating: 0, count: PhysicsWorld.linkColours + 2)
    var looseMasks: [UInt64] = []
    var looseScratch: [UInt32] = []
    /// GPUFractureParams.tuning: fade delay and length (s), damage reach (m), push.
    package var fractureTuning = SIMD4<Float>(6, 1.5, 0.18, 0.15)
    package var fractures: Bool { !fractureNodes.isEmpty }

    /// How far the simulation has gone (whole steps).
    package var stepIndex = 0
    package var time: Float { Float(stepIndex) * PhysicsWorld.stepLength }

    package init(substeps: Int) {
        self.substeps = max(substeps, 1)
    }

    // MARK: - Building

    /// The physics shape of SDF shape `sdf` (made the first time it is asked for; from `prebuilt` if given: a
    /// fractured object's pieces are built side by side, Scene+Fracture.swift).
    private func shape(sdf: Int, _ shape: SDFShape, prebuilt: ShapeBuild? = nil) -> Int {
        if let s = shapeOf[sdf] { return s }
        while sdfShapes.count <= sdf { sdfShapes.append(shape) }
        sdfShapes[sdf] = shape
        var build = prebuilt ?? PhysicsWorld.buildShape(shape, index: sdf, volumes: sdfVolumes)
        build.shape.info.y = UInt32(samples.count)
        build.shape.info.z = UInt32(build.samples.count)
        samples += build.samples
        shapes.append(build.shape)
        shapeOf[sdf] = shapes.count - 1
        massOf[shapes.count - 1] = (build.volume, build.moments)
        return shapes.count - 1
    }

    /// The scene's baked grids, for shapes made of them (before any such shape is added).
    package func setVolumes(_ volumes: [SDFVolume]) { sdfVolumes = volumes }

    /// The pose of shape `s`'s body whose shape space is placed by `transform` (a rotation and a translation).
    private func pose(shape s: Int, _ transform: float4x4) -> (SIMD3<Float>, SIMD4<Float>) {
        let shape = shapes[s]
        let rotation = PhysicsMath.quat(simd_quatf(simd_float3x3(columns: (PhysicsMath.xyz(transform.columns.0),
                                                                           PhysicsMath.xyz(transform.columns.1),
                                                                           PhysicsMath.xyz(transform.columns.2)))))
        let q = PhysicsMath.qnormalize(PhysicsMath.qmul(rotation, shape.comRotation))
        let p = transform * SIMD4(PhysicsMath.xyz(shape.comPosition), 1)
        return (PhysicsMath.xyz(p), q)
    }

    /// A body moving `instance`, SDF shape `sdf`, placed by `transform` (no scale); `density` kg/m^3.
    @discardableResult
    package func addBody(sdf: Int, _ shape: SDFShape, transform: float4x4, instance: Int, density: Float = 500, friction: Float = 0.5,
                 restitution: Float = 0.2, velocity: SIMD3<Float> = .zero, spin: SIMD3<Float> = .zero,
                 prebuilt: ShapeBuild? = nil) -> Int {
        let s = self.shape(sdf: sdf, shape, prebuilt: prebuilt)
        let (p, q) = pose(shape: s, transform)
        let mass = massOf[s]!
        let m = density * mass.volume
        var b = GPUPhysicsBody()
        b.position = SIMD4(p, 1 / m)
        b.rotation = q
        b.velocity = SIMD4(velocity, friction)
        b.angular = SIMD4(spin, restitution)
        b.prevPosition = SIMD4(p, 0)
        b.prevRotation = q
        b.invInertia = SIMD4(1 / (density * mass.moments), shapes[s].comPosition.w)
        b.info = SIMD4(UInt32(s), 0, UInt32(instance), 0)
        bodies.append(b)
        return bodies.count - 1
    }

    /// A kinematic body moving `instance`, SDF shape `sdf`, placed by `transform` (no scale) at the start: it goes where
    /// its column of the pose table says, step by step (PhysicsFlesh.swift), whatever touches it. What it touches it
    /// pushes, carries along by friction and wakes; nothing pushes it back.
    @discardableResult
    package func addKinematicBody(sdf: Int, _ shape: SDFShape, transform: float4x4, instance: Int, friction: Float = 0.6,
                          restitution: Float = 0.1) -> Int {
        let s = self.shape(sdf: sdf, shape)
        let (p, q) = pose(shape: s, transform)
        var b = GPUPhysicsBody()
        b.position = SIMD4(p, 0)
        b.rotation = q
        b.velocity = SIMD4(.zero, friction)
        b.angular = SIMD4(.zero, restitution)
        b.prevPosition = SIMD4(p, 0)
        b.prevRotation = q
        b.invInertia = SIMD4(.zero, shapes[s].comPosition.w)
        b.info = SIMD4(UInt32(s), PhysicsWorld.kinematicBit | UInt32(kinematicColumns) << 8, UInt32(instance), 0)
        kinematicColumns += 1
        bodies.append(b)
        return bodies.count - 1
    }

    /// The pose (centre of mass, rotation) of body `i` whose shape space is placed by `transform`: a pose table's entry.
    package func bodyPose(_ i: Int, _ transform: float4x4) -> (SIMD3<Float>, SIMD4<Float>) { pose(shape: Int(bodies[i].info.x), transform) }

    /// A static collider: SDF shape `sdf` placed by `transform` (it needn't be drawn).
    package func addStatic(sdf: Int, _ shape: SDFShape, transform: float4x4, friction: Float = 0.6, restitution: Float = 0.2) {
        let s = self.shape(sdf: sdf, shape)
        let (p, q) = pose(shape: s, transform)
        var b = GPUPhysicsBody()
        b.position = SIMD4(p, 0)
        b.rotation = q
        b.velocity = SIMD4(.zero, friction)
        b.angular = SIMD4(.zero, restitution)
        b.prevPosition = SIMD4(p, 0)
        b.prevRotation = q
        b.invInertia = SIMD4(.zero, shapes[s].comPosition.w)
        b.info = SIMD4(UInt32(s), 0, PhysicsWorld.none, 0)
        statics.append(b)
        staticBounds.append(shape.bounds(volumes: sdfVolumes).transformed(transform))
    }

    /// A static heightfield (a terrain's sector, in the scene): `side` samples (x, z) `cell` metres apart from `lo` (x, z),
    /// rows along z. Its index among the statics (`updateHeightfield` changes its heights).
    @discardableResult
    package func addStaticHeightfield(lo: SIMD2<Float>, cell: Float, side: SIMD2<Int>, heights: [Float], friction: Float = 0.7,
                              restitution: Float = 0.1) -> Int {
        precondition(heights.count == side.x * side.y && side.x > 1 && side.y > 1, "a height per sample")
        var shape = GPUPhysicsShape(comPosition: SIMD4(Float(side.y), 1, 0, 0),
                                    info: SIMD4(PhysicsShapeKind.heightfield.rawValue, UInt32(samples.count), 0, UInt32(samples.count)))
        shape.params = SIMD4(lo.x, lo.y, cell, Float(side.x))
        shape.comRotation = SIMD4(0, 0, 0, 1)
        samples += PhysicsWorld.packHeights(heights)
        shapes.append(shape)
        let s = shapes.count - 1
        shapes[s].comPosition.y = PhysicsWorld.slopeBound(heights, side: side, cell: cell)
        var b = GPUPhysicsBody()
        b.position = SIMD4(.zero, 0)
        b.rotation = SIMD4(0, 0, 0, 1)
        b.velocity = SIMD4(.zero, friction)
        b.angular = SIMD4(.zero, restitution)
        b.prevPosition = b.position
        b.prevRotation = b.rotation
        b.invInertia = SIMD4(.zero, 0)   // no bounding sphere: its box (staticBounds) is what the broad phase tests
        b.info = SIMD4(UInt32(s), 0, PhysicsWorld.none, 0)
        statics.append(b)
        let lowest = heights.min() ?? 0, highest = heights.max() ?? 0
        staticBounds.append(AABB(lo: SIMD3(lo.x, lowest - 1, lo.y),
                                 hi: SIMD3(lo.x + cell * Float(side.x - 1), highest + 0.5, lo.y + cell * Float(side.y - 1))))
        heightfields.append(statics.count - 1)
        return statics.count - 1
    }

    /// Heightfield static `k`'s heights changed (a brush moved the ground): its samples, slope bound and box. The range
    /// of `samples` that changed (the GPU's copy is written again there: PhysicsGPU.updateSamples).
    @discardableResult
    package func updateHeightfield(_ k: Int, heights: [Float]) -> Range<Int> {
        let s = Int(statics[k].info.x), shape = shapes[s]
        let side = SIMD2(Int(shape.params.w), Int(shape.comPosition.x)), first = Int(shape.info.w)
        guard heights.count == side.x * side.y else { return first..<first }
        let packed = PhysicsWorld.packHeights(heights)
        samples.replaceSubrange(first..<(first + packed.count), with: packed)
        shapes[s].comPosition.y = PhysicsWorld.slopeBound(heights, side: side, cell: shape.params.z)
        let b = staticBounds[k]
        staticBounds[k] = AABB(lo: SIMD3(b.lo.x, (heights.min() ?? 0) - 1, b.lo.z), hi: SIMD3(b.hi.x, (heights.max() ?? 0) + 0.5, b.hi.z))
        return first..<(first + packed.count)
    }

    private static func packHeights(_ heights: [Float]) -> [SIMD4<Float>] {
        stride(from: 0, to: heights.count, by: 4).map { k in
            SIMD4(heights[k], k + 1 < heights.count ? heights[k + 1] : 0, k + 2 < heights.count ? heights[k + 2] : 0,
                  k + 3 < heights.count ? heights[k + 3] : 0)
        }
    }

    /// 1 / sqrt(1 + steepest slope squared): a height over the ground times it is no more than the distance to it.
    private static func slopeBound(_ h: [Float], side: SIMD2<Int>, cell: Float) -> Float {
        var steepest: Float = 0
        for j in 0..<side.y {
            for i in 0..<side.x {
                let k = j * side.x + i
                if i + 1 < side.x { steepest = max(steepest, abs(h[k + 1] - h[k]) / cell) }
                if j + 1 < side.y { steepest = max(steepest, abs(h[k + side.x] - h[k]) / cell) }
            }
        }
        return 1 / (1 + steepest * steepest).squareRoot()
    }

    /// Every body awake (the ground under them moved).
    package func wakeAll() {
        for i in bodies.indices { bodies[i].info.y &= ~PhysicsWorld.asleep }
    }

    /// An endless static plane through `point`, facing `normal`.
    package func addPlane(point: SIMD3<Float>, normal: SIMD3<Float>, friction: Float = 0.6, restitution: Float = 0.2) {
        if shapes.firstIndex(where: { $0.info.x == PhysicsShapeKind.plane.rawValue }) == nil {
            shapes.append(GPUPhysicsShape(comPosition: SIMD4(0, 0, 0, 0), info: SIMD4(PhysicsShapeKind.plane.rawValue, 0, 0, 0)))
        }
        let s = shapes.firstIndex { $0.info.x == PhysicsShapeKind.plane.rawValue }!
        var b = GPUPhysicsBody()
        let q = PhysicsMath.quat(simd_quatf(from: SIMD3(0, 1, 0), to: normalize(normal)))
        b.position = SIMD4(point, 0)
        b.rotation = q
        b.velocity = SIMD4(.zero, friction)
        b.angular = SIMD4(.zero, restitution)
        b.prevPosition = SIMD4(point, 0)
        b.prevRotation = q
        b.invInertia = SIMD4(.zero, 0)   // no bounding sphere: it is tested by its plane
        b.info = SIMD4(UInt32(s), 0, PhysicsWorld.none, 0)
        statics.append(b)
        staticBounds.append(AABB(lo: SIMD3(repeating: -.infinity), hi: SIMD3(repeating: .infinity)))
    }

    /// A particle moving `instance` (a sphere of `radius` centred on its origin).
    package func addParticle(at position: SIMD3<Float>, radius: Float, instance: Int, density: Float = 1500, friction: Float = 0.5,
                     velocity: SIMD3<Float> = .zero) {
        let mass = density * 4 / 3 * Float.pi * radius * radius * radius
        particles.append(GPUPhysicsParticle(position: SIMD4(position, radius), velocity: SIMD4(velocity, friction),
                                            prevPosition: SIMD4(position, 1 / mass), info: SIMD4(UInt32(instance), 0, 0, 0)))
    }

    /// A cloth: `columns` x `rows` vertices from `origin` along `across` and `down` (the whole width and height),
    /// each a particle of `thickness` radius; `pinned` vertices (row-major indices) never move. `vertexBase`: where its
    /// vertices are in the scene's vertex buffer (the mesh that draws it). Stretch and shear hold it (`stretch`
    /// compliance), every other vertex along the rows and columns bends it (`bend`).
    package func addCloth(origin: SIMD3<Float>, across: SIMD3<Float>, down: SIMD3<Float>, columns: Int, rows: Int, pinned: Set<Int>,
                  thickness: Float, density: Float = 0.3, friction: Float = 0.6, vertexBase: Int,
                  stretch: Float = 0, bend: Float = 2e-3) {
        let first = particles.count
        let area = length(across) * length(down)
        let mass = density * area / Float(columns * rows)   // kg/m^2 over the vertices
        func at(_ c: Int, _ r: Int) -> SIMD3<Float> {
            origin + across * Float(c) / Float(columns - 1) + down * Float(r) / Float(rows - 1)
        }
        for r in 0..<rows {
            for c in 0..<columns {
                let v = r * columns + c
                particles.append(GPUPhysicsParticle(position: SIMD4(at(c, r), thickness), velocity: SIMD4(.zero, friction),
                                                    prevPosition: SIMD4(at(c, r), pinned.contains(v) ? 0 : 1 / mass),
                                                    info: SIMD4(PhysicsWorld.none, PhysicsWorld.clothBit, UInt32(vertexBase + v),
                                                                UInt32(cloths.count))))
            }
        }
        func link(_ c0: Int, _ r0: Int, _ c1: Int, _ r1: Int, _ compliance: Float) {
            guard c1 >= 0, c1 < columns, r1 < rows else { return }
            let a = first + r0 * columns + c0, b = first + r1 * columns + c1
            unsortedConstraints.append(GPUPhysicsConstraint(a: UInt32(a), b: UInt32(b),
                                                            rest: length(at(c0, r0) - at(c1, r1)), compliance: compliance))
        }
        for r in 0..<rows {
            for c in 0..<columns {
                link(c, r, c + 1, r, stretch)
                link(c, r, c, r + 1, stretch)
                link(c, r, c + 1, r + 1, stretch)
                link(c, r, c - 1, r + 1, stretch)
                link(c, r, c + 2, r, bend)
                link(c, r, c, r + 2, bend)
            }
        }
        cloths.append(Cloth(first: first, columns: columns, rows: rows, vertexBase: vertexBase))
    }

    /// A joint between bodies `a` and `b` at `point` (world), with `axis` (unit: along `b`, say a limb) and `reference`
    /// (a direction across it) as they are now: its angles are 0 in the pose the bodies have now. A ball joint's cone
    /// is about `cone` (unit, world; `axis` if nil), which `axis` must be inside: a shoulder's points out and forward
    /// from an arm hanging down. With a cone, the reference is across both. `b` hangs from `a`: the two never
    /// collide, and `b` can hang from one body only (a ragdoll is a tree).
    package func addJoint(_ a: Int, _ b: Int, at point: SIMD3<Float>, axis: SIMD3<Float>, reference: SIMD3<Float>, _ kind: PhysicsJoint,
                  cone: SIMD3<Float>? = nil, damping: Float = PhysicsJoint.damping) {
        precondition(a != b && bodies[b].info.w == 0, "body \(b) already hangs from a joint")
        func local(_ i: Int, _ v: SIMD3<Float>) -> SIMD3<Float> { PhysicsMath.qrot(PhysicsMath.qconj(bodies[i].rotation), v) }
        let centre = cone ?? axis, both = cross(axis, centre)
        precondition(kind.kind == .ball || cone == nil, "a hinge has no cone")
        precondition(acos(min(dot(axis, centre), 1)) <= kind.swing + 1e-4 || kind.kind == .hinge, "the joint starts outside its cone")
        let ref = length(both) > 1e-3 ? normalize(both) : normalize(reference - axis * dot(reference, axis))
        var j = GPUPhysicsJoint()
        j.anchorA = SIMD4(local(a, point - PhysicsMath.xyz(bodies[a].position)), 0)
        j.anchorB = SIMD4(local(b, point - PhysicsMath.xyz(bodies[b].position)), 0)
        j.axisA = SIMD4(local(a, centre), kind.lo)
        j.axisB = SIMD4(local(b, axis), kind.hi)
        j.referenceA = SIMD4(local(a, ref), kind.swing)
        j.referenceB = SIMD4(local(b, ref), damping)
        j.info = SIMD4(UInt32(a), UInt32(b), kind.kind.rawValue, 0)
        unsortedJoints.append(j)
        bodies[b].info.w = UInt32(a) + 1
    }

    /// Bodies `range` are one ragdoll: they sleep and wake together.
    package func addRagdoll(_ range: Range<Int>) {
        ragdolls.append(SIMD2(UInt32(range.lowerBound), UInt32(range.count)))
    }

    /// Whether a joint joins bodies `i` and `j` (then they don't collide).
    @inline(__always) package static func joined(_ a: GPUPhysicsBody, _ i: Int, _ b: GPUPhysicsBody, _ j: Int) -> Bool {
        a.info.w == UInt32(j) + 1 || b.info.w == UInt32(i) + 1
    }

    /// The joints in colours, as the cloth's constraints are.
    private func colourJoints() {
        var used: [Int: UInt64] = [:]
        var colour = [Int](repeating: 0, count: unsortedJoints.count)
        for (i, j) in unsortedJoints.enumerated() {
            let a = Int(j.info.x), b = Int(j.info.y)
            let c = (~((used[a] ?? 0) | (used[b] ?? 0))).trailingZeroBitCount
            precondition(c < PhysicsWorld.maxJointColours, "a body in more than \(PhysicsWorld.maxJointColours - 1) joints")
            colour[i] = c
            used[a, default: 0] |= 1 << c
            used[b, default: 0] |= 1 << c
        }
        joints = []
        jointStarts = [0]
        for c in 0..<((colour.max() ?? -1) + 1) {
            joints += unsortedJoints.indices.filter { colour[$0] == c }.map { unsortedJoints[$0] }
            jointStarts.append(UInt32(joints.count))
        }
    }

    /// The constraints in colours: each takes the first colour none of its vertices' constraints has (greedy).
    private func colourConstraints() {
        var used: [Int: UInt64] = [:]   // per vertex, the colours its constraints have
        var colour = [Int](repeating: 0, count: unsortedConstraints.count)
        for (i, k) in unsortedConstraints.enumerated() {
            let taken = (used[Int(k.a)] ?? 0) | (used[Int(k.b)] ?? 0)
            let c = (~taken).trailingZeroBitCount
            precondition(c < 64, "a cloth vertex in more than 63 constraints")
            colour[i] = c
            used[Int(k.a), default: 0] |= 1 << c
            used[Int(k.b), default: 0] |= 1 << c
        }
        let colours = (colour.max() ?? -1) + 1
        constraints = []
        colourStarts = [0]
        for c in 0..<colours {
            constraints += unsortedConstraints.indices.filter { colour[$0] == c }.map { unsortedConstraints[$0] }
            colourStarts.append(UInt32(constraints.count))
        }
    }

    /// Once everything is in: the arrays the steps use, and the start to replay from.
    package func finish() {
        colourConstraints()
        colourJoints()
        (tets, tetStarts) = PhysicsWorld.colourTets(unsortedTets)
        finishFracture()
        pairs = [GPUPhysicsPair](repeating: GPUPhysicsPair(), count: bodies.count * PhysicsWorld.maxPairs)
        pairCounts = [UInt32](repeating: 0, count: bodies.count)
        contacts = [GPUPhysicsContact](repeating: GPUPhysicsContact(), count: pairs.count * PhysicsWorld.maxContacts)
        neighbours = [UInt32](repeating: 0, count: particles.count * PhysicsWorld.maxNeighbours)
        neighbourCounts = [UInt32](repeating: 0, count: particles.count)
        colliders = [UInt32](repeating: 0, count: particles.count * PhysicsWorld.maxColliders)
        colliderCounts = [UInt32](repeating: 0, count: particles.count)
        initialBodies = bodies
        initialParticles = particles
        initialHairVertices = hairVertices
        initialWelds = welds
        finishCars()
        resetFluids()
    }

    /// The per-body weld lists (once the welds are in).
    private func finishFracture() {
        guard fractures else { return }
        while fractureNodes.count < bodies.count { fractureNodes.append(GPUFractureNode()) }
        fractureState = [GPUFractureState](repeating: GPUFractureState(), count: bodies.count)
        shapeBoxes = shapes.flatMap { shape -> [SIMD4<Float>] in
            let kind = PhysicsShapeKind(rawValue: shape.info.x)
            let first = Int(shape.info.y), end = first + Int(shape.info.z)
            guard kind != .plane && kind != .heightfield && end > first else {
                return [.zero, SIMD4(repeating: shape.comPosition.w)]   // (its sphere's)
            }
            var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
            for k in first..<end {
                let q = samples[k]
                lo = simd_min(lo, PhysicsMath.xyz(q) - q.w)
                hi = simd_max(hi, PhysicsMath.xyz(q) + q.w)
            }
            return [SIMD4((lo + hi) / 2, 0), SIMD4((hi - lo) / 2, 0)]
        }
        var lists = [[SIMD2<UInt32>]](repeating: [], count: bodies.count)
        for (w, weld) in welds.enumerated() {
            lists[Int(weld.info.x)].append(SIMD2(weld.info.y, UInt32(w)))
            lists[Int(weld.info.y)].append(SIMD2(weld.info.x, UInt32(w)))
        }
        weldStarts = [0]
        weldList = []
        for l in lists {
            weldList += l.sorted { $0.x < $1.x }
            weldStarts.append(UInt32(weldList.count))
        }
    }

    /// Back to the start.
    package func reset() {
        bodies = initialBodies
        particles = initialParticles
        hairVertices = initialHairVertices
        for i in hairStrands.indices { hairStrands[i].info.w = 0 }
        welds = initialWelds
        for i in fractureState.indices { fractureState[i] = GPUFractureState() }
        for i in stepMotion.indices { stepMotion[i] = .zero }
        breakLog.removeAll()
        breakSteps.removeAll()
        breakTotal = 0
        demolition.reset()
        resetCars()
        broadEpoch = -1
        narrowEpoch = -1   // (its welds are back)
        resetFluids()
        stepIndex = 0
        stepper?.reset(self)
    }

    /// The grid's cell: twice the largest bounding sphere a body may have in a step (its radius, its travel, the margin).
    package var cellSize: Float {
        // (The largest bounding radius, as `bodies.map(\.invInertia.w).max()` finds it, without the array.)
        var r: Float = 1
        for (i, b) in bodies.enumerated() where i == 0 || r < b.invInertia.w { r = b.invInertia.w }
        return 2 * (r + PhysicsWorld.cellSpeed * PhysicsWorld.stepLength + PhysicsWorld.margin)
    }

    /// Buckets of the GPU's hash grid: a power of two, twice the bodies at least.
    package var buckets: Int { PhysicsWorld.buckets(bodies.count) }
    package var particleBuckets: Int { PhysicsWorld.buckets(particles.count) }
    package static func buckets(_ n: Int) -> Int { max(64, 1 << Int(ceil(log2(Double(max(n, 1) * 2))))) }

    /// The particles' grid cell: twice the largest reach a particle has in a step.
    package var particleCellSize: Float {
        var r: Float = 0.05
        for (i, q) in particles.enumerated() where i == 0 || r < q.position.w { r = q.position.w }
        return 2 * (r + PhysicsWorld.particleSpeed * PhysicsWorld.stepLength + PhysicsWorld.margin)
    }

    package var params: GPUPhysicsParams {
        GPUPhysicsParams(gravity: SIMD4(gravity, PhysicsWorld.stepLength / Float(substeps)),
                         counts: SIMD4(UInt32(bodies.count), UInt32(statics.count), UInt32(PhysicsWorld.maxPairs), UInt32(buckets)),
                         grid: SIMD4(cellSize, PhysicsWorld.margin, PhysicsWorld.topSpeed, PhysicsWorld.stepLength),
                         sleep: SIMD4(0.05, PhysicsWorld.sleepTurn, 0.5, PhysicsWorld.cellSpeed),
                         particles: SIMD4(UInt32(particles.count), UInt32(particleBuckets), UInt32(PhysicsWorld.maxNeighbours),
                                          UInt32(PhysicsWorld.maxColliders)),
                         particleGrid: SIMD4(particleCellSize, PhysicsWorld.particleSpeed, PhysicsWorld.clothDrag, PhysicsWorld.particleRest),
                         cloth: SIMD4(UInt32(constraints.count), UInt32(colourStarts.count - 1), UInt32(jointStarts.count - 1),
                                      UInt32(ragdolls.count)),
                         rolling: SIMD4(PhysicsWorld.rollingResistance, PhysicsWorld.spinningResistance, 0.1, PhysicsWorld.wakeTurn),
                         soft: SIMD4(UInt32(tets.count), UInt32(tetStarts.count - 1), UInt32(softVertices.count), UInt32(softBodies.count)),
                         softDamping: SIMD4(PhysicsWorld.softDrag, PhysicsWorld.softLinkDamping, Float(substeps), 0))
    }

    // MARK: - Time

    /// How many steps reach `time` (from the start again if it is behind: `reset` first, which this says). Before 0
    /// the world waits at its start.
    package func stepsTo(_ time: Float) -> (steps: Int, restart: Bool) {
        let target = max(Int((time / PhysicsWorld.stepLength).rounded(.down)), 0)
        return target < stepIndex ? (target, true) : (target - stepIndex, false)
    }

    /// Steps on the CPU to `time`.
    package func advance(to time: Float) {
        let (steps, restart) = stepsTo(time)
        if restart { reset() }
        PhysicsPool.shared.run { for _ in 0..<steps { step() } }   // (the workers awake once for the lot)
    }

    /// ...`atMost` steps a call: further behind (a slow frame), the world skips the rest of the time.
    package func advance(to time: Float, atMost limit: Int) {
        var (steps, restart) = stepsTo(time)
        if restart { reset() }
        if steps > limit { stepIndex += steps - limit; steps = limit }
        PhysicsPool.shared.run { for _ in 0..<steps { step() } }
    }

    /// For the GPU: the steps that reach `time` (from the start, `restart`), counted as run.
    package func claim(to time: Float) -> (steps: Int, restart: Bool) {
        let (steps, restart) = stepsTo(time)
        if restart { stepIndex = 0 }
        stepIndex += steps
        return (steps, restart)
    }

    // MARK: - Picking

    /// Body `i`'s pose as last drawn.
    package func drawnPose(_ i: Int) -> (position: SIMD3<Float>, rotation: SIMD4<Float>) {
        drawnPoses.count == 2 * bodies.count ? (PhysicsMath.xyz(drawnPoses[2 * i]), drawnPoses[2 * i + 1])
                                             : (PhysicsMath.xyz(bodies[i].position), bodies[i].rotation)
    }

    /// The nearest body the ray from `origin` along `direction` (unit) meets, where it meets it (in the body's space)
    /// and how far along: each body whose bounding sphere the ray crosses, sphere-traced through its distance.
    /// `pieces`: a fractured object's anchored pieces too (a blast's aim), which nothing else moves.
    package func pick(origin: SIMD3<Float>, direction: SIMD3<Float>, pieces: Bool = false) -> (body: Int, anchor: SIMD3<Float>, distance: Float)? {
        var best: (body: Int, anchor: SIMD3<Float>, distance: Float)?
        // (Not what nothing moves: a kinematic body, a mount; nor a hidden one: disabled, as last drawn when the GPU
        // steps the world, whose `bodies` are the start's.)
        let drawn = drawnPoses.count == 2 * bodies.count
        for i in bodies.indices where (bodies[i].position.w > 0 || (pieces || drawn) && bodies[i].info.y & PhysicsWorld.pieceBit != 0)
            && !(drawn ? drawnPoses[2 * i].w >= 0.999 : bodies[i].info.y & PhysicsWorld.disabledBit != 0) {
            let (x, q) = drawnPose(i)
            let radius = bodies[i].invInertia.w, oc = origin - x
            let b = dot(oc, direction), c = dot(oc, oc) - radius * radius, disc = b * b - c
            guard disc >= 0 else { continue }
            var t = max(-b - sqrt(disc), 0)
            let end = min(-b + sqrt(disc), best?.distance ?? .infinity)
            for _ in 0..<64 where t < end {
                let local = PhysicsMath.qrot(PhysicsMath.qconj(q), origin + direction * t - x)
                let d = distance(shape: Int(bodies[i].info.x), local)
                if d < 1e-3 {
                    best = (i, local, t)
                    break
                }
                t += max(d, 1e-4)
            }
        }
        return best
    }

    // MARK: - Drawing

    /// Body `i`'s instance transform: its shape space in the world (shrunk to nothing if it is disabled, smaller as
    /// it fades: Physics+Fracture.swift).
    /// Body `b`'s instance transform (its record given: a stepper's drawn copy), drawn at `scale` about its centre.
    package func transform(_ b: GPUPhysicsBody, scale s: Float) -> float4x4 {
        let shape = shapes[Int(b.info.x)]
        return physicsBodyTransform(position: PhysicsMath.xyz(b.position), rotation: b.rotation, comPosition: shape.comPosition,
                                    comRotation: shape.comRotation, scale: s)
    }

    package func transform(_ i: Int) -> float4x4 {
        transform(i, position: PhysicsMath.xyz(bodies[i].position), rotation: bodies[i].rotation, scale: fractures ? drawnScale(i) : 1)
    }

    /// Particle `i`'s instance transform.
    package func particleTransform(_ i: Int) -> float4x4 { translate(PhysicsMath.xyz(particles[i].position)) }

    /// ...for the pose given (the GPU's), drawn at `scale` about its centre of mass.
    package func transform(_ i: Int, position: SIMD3<Float>, rotation: SIMD4<Float>, scale s: Float = 1) -> float4x4 {
        let shape = shapes[Int(bodies[i].info.x)]
        return physicsBodyTransform(position: position, rotation: rotation, comPosition: shape.comPosition,
                                    comRotation: shape.comRotation, scale: s)
    }

    /// How small a hidden body is drawn (Scene.addParticles hides a mesh particle so).
    package static let hiddenScale: Float = 1e-4
}

/// A body's instance transform: its shape space in the world, for its pose (`position`, `rotation`) and its shape's
/// centre of mass, drawn at `scale` about it (PhysicsWorld.transform's). A free function on plain values, and
/// inlinable: the scene's per-body loops call it from another module.
@inlinable @inline(__always) package func physicsBodyTransform(position: SIMD3<Float>, rotation: SIMD4<Float>, comPosition: SIMD4<Float>,
                                                             comRotation: SIMD4<Float>, scale s: Float) -> float4x4 {
    let q = quatMultiply(rotation, quatConjugate(comRotation))
    let turned = translate(position) * float4x4(quatToSIMD(q))
    return (s < 1 ? turned * scale(max(s, 1e-4)) : turned) * translate(-dropW(comPosition))   // (1e-4: PhysicsWorld.hiddenScale)
}

/// Whether a body moves (PhysicsWorld.moves), from its record's position (w: its inverse mass) and info.
@inlinable @inline(__always) package func physicsBodyMoves(position: SIMD4<Float>, info: SIMD4<UInt32>) -> Bool {
    position.w > 0 && info.y & (physicsAsleep | physicsDisabledBit) == 0
}

// PhysicsWorld.none and the bodies' flags the scene's loops read per body, as constants they can inline from another
// module (PhysicsTests checks they are the world's).
@inlinable package var physicsNone: UInt32 { ~0 }
@inlinable package var physicsAsleep: UInt32 { 1 }
@inlinable package var physicsDisabledBit: UInt32 { 4 }
@inlinable package var physicsKinematicBit: UInt32 { 2 }

/// What a joint keeps (PhysicsWorld.addJoint): GPUPhysicsJoint.info.z.
package enum PhysicsJointKind: UInt32 {
    case ball = 0, hinge
}

/// A joint's kind and limits (radians): a ball joint's swing cone (the most its two axes part) and its twist about
/// them; a hinge's turn about its axis.
package struct PhysicsJoint {
    package var kind: PhysicsJointKind
    package var lo: Float
    package var hi: Float
    package var swing: Float = 0
    /// How fast two joined bodies' relative turning fades by default (1/s): a ragdoll's limbs don't flail on for ever,
    /// and a pile of them settles (24 ragdolls slept by 15 s at 6/s, by 27 s at 2/s).
    package static let damping: Float = 6

    package static func ball(swing: Float, twist: ClosedRange<Float>) -> PhysicsJoint {
        PhysicsJoint(kind: .ball, lo: twist.lowerBound, hi: twist.upperBound, swing: swing)
    }
    package static func hinge(_ range: ClosedRange<Float>) -> PhysicsJoint {
        PhysicsJoint(kind: .hinge, lo: range.lowerBound, hi: range.upperBound)
    }
}
