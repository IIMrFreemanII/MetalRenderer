// ---------------------------------------------------------------------------------------------
// Rigid-body physics (Physics.swift): the GPU's step, one thread per body, as PhysicsCPU.swift runs it
// ---------------------------------------------------------------------------------------------

// The stages are PhysicsCPU.swift's, in its order, with the same arithmetic: the CPU's step is this one's reference.
// A stage that reads other bodies reads them from the buffer the stage before wrote and writes the other one (Jacobi),
// and every sum is a gather over a body's own list in a fixed order, so a run is the same every time: no float atomics.
// The only atomics build the hash grid's buckets, whose order nothing depends on (a body keeps its lowest partners).

constant uint PHYS_STATIC = 0x80000000u, PHYS_NONE = 0xFFFFFFFFu, PHYS_ASLEEP = 1u;
constant uint PHYS_KINEMATIC = 2u;   // PhysicsBody.info.y: a kinematic body (PhysicsWorld.kinematicBit), its column << 8
// ...a disabled body, a fractured object's piece, one the ground holds (PhysicsWorld.disabledBit, pieceBit, anchoredBit)
constant uint PHYS_DISABLED = 4u, PHYS_PIECE = 8u, PHYS_ANCHORED = 16u;
constant uint PHYS_PAIRS = 16, PHYS_CONTACTS = 4;   // PhysicsWorld.maxPairs, maxContacts
constant uint PHYS_COLOURS = 32, PHYS_ROUNDS = 64;  // PhysicsWorld.maxColours, maxRounds
constant uint PHYS_LEFTOVER = 0xFFFFFFFEu;          // PhysicsWorld.leftover
constant uint PHYS_ONE_SIDED = 0xFFFFFFFDu;         // PhysicsWorld.oneSided
constant uint PHYS_IDLE = 0xFFFFFFFCu;              // PhysicsWorld.idlePair
constant uint PHYS_SDF = 0, PHYS_SPHERE = 1, PHYS_CAPSULE = 2, PHYS_BOX = 3, PHYS_PLANE = 4, PHYS_HEIGHTFIELD = 5;   // PhysicsShapeKind
constant uint PHYS_REFINE_STEPS = 6;
constant float PHYS_GRADIENT_STEP = 1e-3f;
constant float PHYS_PUSH_SPEED = 3.0f;              // PhysicsWorld.pushSpeed
constant float PHYS_SOFT_PUSH_SPEED = 10.0f;        // PhysicsWorld.softPushSpeed
constant float PHYS_GYRATION = 0.15f;               // PhysicsWorld.gyration
constant float PHYS_STEP = 1.0f / 60.0f;            // PhysicsWorld.stepLength
constant float PHYS_IMPACT_SPEED = 1.0f, PHYS_FREED_PUSH = 4.0f;   // PhysicsWorld.impactSpeed, freedPush
constant float PHYS_HOLD_AFTER_BREAK = 0.25f;                        // PhysicsWorld.holdAfterBreak
constant float PHYS_WELD_GAP = 3e-3f, PHYS_WELD_TWIST = 0.03f;     // PhysicsWorld.weldGap, weldTwist

struct PhysicsBody {
    float4 position;       // centre of mass; w = inverse mass
    float4 rotation;       // body -> world
    float4 velocity;       // w = friction
    float4 angular;        // w = restitution
    float4 prevPosition;   // w = how long it has been still
    float4 prevRotation;
    float4 invInertia;     // w = bounding radius
    uint4  info;           // x = shape, y = flags, z = instance, w = the body a joint hangs it from + 1 (0: none)
};
static_assert(sizeof(PhysicsBody) == 128, "PhysicsBody: GPUPhysicsBody");
// PhysicsWorld.held: an anchored piece the ground still holds.
inline bool physHeld(PhysicsBody b) { return (b.info.y & PHYS_ANCHORED) != 0 && b.position.w == 0.0f; }

// A joint between two bodies: GPUPhysicsJoint (PhysicsCPU.solveJoint).
struct PhysicsJoint {
    float4 anchorA, anchorB;
    float4 axisA;          // w = lo
    float4 axisB;          // w = hi
    float4 referenceA;     // w = a ball joint's swing
    float4 referenceB;     // w = damping
    uint4  info;           // x = A, y = B, z = kind
};
static_assert(sizeof(PhysicsJoint) == 112, "PhysicsJoint: GPUPhysicsJoint");
constant uint PHYS_HINGE = 1;   // PhysicsJointKind.hinge

// A fractured object's node as its body (GPUFractureNode, Physics+Fracture.swift).
struct PhysicsFractureNode {
    uint4  info;       // x = parent body (none: a root), y = first child body, z = children, w = flags (1: anchored)
    float4 offset;     // its centre of mass in its parent's body space; w = the impact that breaks it (0: no children)
    float4 rotation;   // its rotation in its parent's
    float4 extra;      // x = inverse mass once free, y = the impact that frees it, z = its radius if it fades, w = material
};
static_assert(sizeof(PhysicsFractureNode) == 64, "PhysicsFractureNode: GPUFractureNode");

// A weld between two pieces (GPUFractureWeld).
struct PhysicsFractureWeld {
    float4 anchorA;    // A's body space; w = the force it holds (N)
    float4 anchorB;    // B's body space; w = its lever (m)
    float4 rest;       // B's rotation in A's
    uint4  info;       // x = A, y = B, z = 1 once broken (2: loose), w = its load lately (a float's bits)
    float4 loose;      // once loose: x = fatigue, y = time left (s), z = why it let go; w = half its face's width
};
static_assert(sizeof(PhysicsFractureWeld) == 80, "PhysicsFractureWeld: GPUFractureWeld");

// A fractured body's step (GPUFractureState).
struct PhysicsFractureState {
    float4 strain;     // x = this step's impacts (N s), y = time lying still, z = taken over from its parent, w = verdict
    float4 impact;     // xyz = impacts' points x impulse, w = impulse
    float4 direction;  // xyz = their push x impulse, w = its drawn scale
    float4 hold;       // x = how much longer (s) it is held after its parent broke, y = how much longer it is shaken
};
static_assert(sizeof(PhysicsFractureState) == 64, "PhysicsFractureState: GPUFractureState");

struct PhysicsFractureCommand {
    uint4  info;       // x = first step, y = kind, z = body, w = steps
    float4 origin;     // w = radius
    float4 direction;  // w = speed
};
static_assert(sizeof(PhysicsFractureCommand) == 48, "PhysicsFractureCommand: GPUFractureCommand");
constant uint PHYS_SHOOT = 0, PHYS_BLAST = 1, PHYS_WAKE = 2, PHYS_RELEASE = 3;   // PhysicsWorld.FractureCommand

// Where a piece broke, for the dust (ParticleSim.metal's particleInjectKernel): in a ring of steps (PHYS_RING_SLOTS,
// each a header uint4: its step + 1, how many events; then PHYS_RING_EVENTS events each), GPUBreakEvent.
struct PhysicsBreakEvent {
    float4 position;   // its centre of mass; w = its radius
    float4 velocity;   // w = its material (FractureMaterial)
};
static_assert(sizeof(PhysicsBreakEvent) == 32, "PhysicsBreakEvent: GPUBreakEvent");
constant uint PHYS_RING_SLOTS = 64, PHYS_RING_EVENTS = 256;   // PhysicsWorld.ringSlots, ringEvents

struct PhysicsFractureParams {
    uint4  counts;     // bodies, welds, commands
    float4 tuning;     // fade delay, fade length, damage reach, push
    float4 shaken;     // x = how long an impact shakes a piece (s; 0 without loose joints)
};
static_assert(sizeof(PhysicsFractureParams) == 48, "PhysicsFractureParams: GPUFractureParams");

// Loose joints (GPULooseParams, LooseJoints; all 0 without).
struct PhysicsLoose {
    float4 play;       // slack, reach (m), bend (rad), give (m)
    float4 hold;       // bendGive (rad), share, fatigueFloor, fatigueLimit
    float4 time;       // damping (1/s), massRatio, lifetime (s), lifetimeSpread
    float4 flags;      // x = 1: on
};
static_assert(sizeof(PhysicsLoose) == 64, "PhysicsLoose: GPULooseParams");

// The loose links (PhysicsWorld.looseLinks, looseStarts): PHYS_LINK_HEAD words, where each colour's run starts
// (PHYS_LINK_COLOURS of them, then those no colour took, then the end), how many colours, how many links, whether a
// weld went loose since the gather (PHYS_LINK_NEW: 1); then the welds in their colours (physicsLooseGatherKernel).
constant uint PHYS_LINK_COLOURS = 64, PHYS_LINK_HEAD = PHYS_LINK_COLOURS + 5;   // PhysicsWorld.linkColours, PhysicsGPU.linkHead
constant uint PHYS_LINK_NEW = PHYS_LINK_COLOURS + 4;

// The substeps' tables bound as one (PhysicsGPU: the kernel's buffer slots are all taken): the soft bodies' tets by
// colour, where each colour starts, the welds, each body's fracture state; the loose links, per body the colours its
// links took, per body its welds (from weldStarts: (partner, weld)); the loose joints.
struct PhysicsTables {
    device const struct PhysicsTet* tets;
    device const uint*              tetStarts;
    device PhysicsFractureWeld*     welds;
    device PhysicsFractureState*    fracture;
    uint4                           flags;      // x = 1: there are fractured objects; y = 1: the kicks by Jacobi
    device uint*                    links;
    device ulong*                   masks;
    device const uint*              weldStarts;
    device const uint2*             weldList;
    PhysicsLoose                    loose;
    // The kicks by Jacobi (PhysicsGPU.kicks; flags.y): per pair entry its kick for both bodies (4 a entry: a's
    // velocity, w its PHYS_KICK_* flags; a's spin; b's velocity; b's spin) and its impacts' strikes (2: the
    // impulses' sum of the point by the impulse, their sum; of the normal by the impulse, the hardest); per body where
    // the entries that touch it start in `touchList` (then the end, then each body's cursor).
    device float4*                  kicks;
    device float4*                  strikes;
    device uint*                    touches;
    device uint*                    touchList;
};
constant uint PHYS_JOINT_ITERATIONS = 2;   // PhysicsWorld.jointIterations

struct PhysicsShape {
    float4 comPosition;    // w = bounding radius
    float4 comRotation;
    float4 params;
    uint4  info;           // x = kind, y = first sample, z = samples, w = SDF shape
};
static_assert(sizeof(PhysicsShape) == 64, "PhysicsShape: GPUPhysicsShape");

struct PhysicsPair {
    uint partner;
    uint contacts;
    uint link;
    uint pad;
};
static_assert(sizeof(PhysicsPair) == 16, "PhysicsPair: GPUPhysicsPair");

struct PhysicsContact {
    float4 normal;         // w = separation found at
    float4 anchorA;        // w = A's radius
    float4 anchorB;        // w = B's radius
    float4 lambda;         // x = lambda, y = normal speed before
};
static_assert(sizeof(PhysicsContact) == 64, "PhysicsContact: GPUPhysicsContact");

struct PhysicsParams {
    float4 gravity;        // w = substep
    uint4  counts;         // bodies, statics, pairs per body, hash buckets
    float4 grid;           // cell, margin, top speed, step
    float4 sleep;          // still speed, still turn rate, time to sleep, cell speed
    uint4  particles;      // particles, their hash buckets, neighbours each, colliders each
    float4 particleGrid;   // their cell size, the speed their reach allows for, a cloth's air drag, rest speed
    uint4  cloth;          // constraints, their colours, the joints' colours, ragdolls
    float4 rolling;        // rolling resistance, spinning resistance, wake speed, wake turn rate
    uint4  soft;           // soft bodies' tets, their colours, drawn vertices, soft bodies
    float4 softDamping;    // their air drag, their links' damping (s)
};
static_assert(sizeof(PhysicsParams) == 160, "PhysicsParams: GPUPhysicsParams");

constant uint PHYS_CLOTH = 1u;   // PhysicsParticle.info.y: a cloth's vertex (PhysicsWorld.clothBit)
constant uint PHYS_SOFT = 2u;    // ...a soft body's particle (PhysicsWorld.softBit)
constant uint PHYS_SKIN = 4u;    // ...a skin's (PhysicsWorld.skinBit)

// A soft body's tet: GPUPhysicsTet (PhysicsSoft.swift).
struct PhysicsTet {
    uint4 ids;
    float rest;         // six times its volume at rest
    float compliance;
    float damping;
    uint  fibre;        // a muscle's tet: its fibre + 1 (PhysicsFlesh.swift); 0: none
};
static_assert(sizeof(PhysicsTet) == 32, "PhysicsTet: GPUPhysicsTet");

// A soft body's drawn vertex: GPUSoftVertex.
struct PhysicsSoftVertex {
    uint4 info;      // x = its place in the vertex buffer, y = its mesh's prevOffset, z = its soft body,
                     // w = its ring's start << 5 | its triangles
    uint4 embeds;    // x = its first PhysicsSoftEmbed, y = how many; a car's: z = PHYS_CAR_VERTEX | its pane or lamp (1 +
                     // its place, low byte) | PHYS_CAR_LAMP, w = its car's first node
};
// PhysicsWorld.carVertexBit, lampBit.
constant uint PHYS_CAR_VERTEX = 1u << 31, PHYS_CAR_LAMP = 1u << 8;
static_assert(sizeof(PhysicsSoftVertex) == 32, "PhysicsSoftVertex: GPUSoftVertex");

// Where a drawn vertex is in one of the tets it follows: GPUSoftEmbed.
struct PhysicsSoftEmbed {
    float4 bary;     // weights of the tet's last three particles; w = this tet's share
    uint4  ids;      // the tet's particles
};
static_assert(sizeof(PhysicsSoftEmbed) == 32, "PhysicsSoftEmbed: GPUSoftEmbed");
// ...or, by ids.w, on a body (ids.x; bary.xyz in its space) or on a skin's triangle (ids.xyz; bary.xy the last two's
// weights, bary.z how far out along its normal): GPUSoftEmbed.bodyKind, triangleKind.
constant uint PHYS_EMBED_BODY = 0x80000001u, PHYS_EMBED_TRIANGLE = 0x80000002u;

// The flesh (PhysicsFlesh.swift): one buffer, this header, then its parts (each from a 16-byte word).
struct PhysicsFleshHeader {
    uint4 counts;   // kinematic bodies (the pose table's columns), its rows, muscles, pins
    uint4 more;     // fibres, skin attachments, the clock (steps run), 0
    uint4 at;       // where the pose table, the muscles, their activations and the fibres start
    uint4 at2;      // where the pins and the skin's attachments start
};
static_assert(sizeof(PhysicsFleshHeader) == 64, "PhysicsFleshHeader: GPUFleshHeader");
struct PhysicsFleshPin {
    float4 restA, restB;   // in each bone's space; w = its weight
    uint   particle, bodyA, bodyB;
    float  compliance;
};
static_assert(sizeof(PhysicsFleshPin) == 48, "PhysicsFleshPin: GPUFleshPin");
struct PhysicsMuscle {
    float4 axisA, axisB;   // each bone's axis in its space
    float4 range;          // the angle it starts at, the one it is full at, how full
    uint   bodyA, bodyB, pad0, pad1;
};
static_assert(sizeof(PhysicsMuscle) == 64, "PhysicsMuscle: GPUMuscle");
struct PhysicsFleshFibre {
    float4 g;              // Dm^-1 f; w = how far it shortens at full activation
    uint   muscle;
    float  compliance;
    uint   pad0, pad1;
};
static_assert(sizeof(PhysicsFleshFibre) == 32, "PhysicsFleshFibre: GPUFleshFibre");
struct PhysicsSkinAttach {
    float4 bary;           // where it rests in the tet; w = how far it may slide
    float4 deep;           // a point under it in the same tet; w = the slide's compliance
    uint4  ids;            // the tet's particles
    uint   particle;
    float  compliance;     // along the normal
    uint   pad0, pad1;
};
static_assert(sizeof(PhysicsSkinAttach) == 64, "PhysicsSkinAttach: GPUSkinAttach");

struct PhysicsConstraint {
    uint  a, b;
    float rest;
    float compliance;
};
static_assert(sizeof(PhysicsConstraint) == 16, "PhysicsConstraint: GPUPhysicsConstraint");

// A body held by the mouse: GPUPhysicsGrab.
struct PhysicsGrab {
    float4 target;   // w = 1 while held
    float4 anchor;   // the body's space
    uint   body, pad0, pad1, pad2;
};
static_assert(sizeof(PhysicsGrab) == 48, "PhysicsGrab: GPUPhysicsGrab");
constant float PHYS_HOLD_PULL = 0.03f, PHYS_HOLD_DAMPING = 8.0f;   // PhysicsWorld.holdPull, holdDamping

struct PhysicsParticle {
    float4 position;       // w = radius
    float4 velocity;       // w = friction
    float4 prevPosition;   // w = inverse mass
    uint4  info;           // x = instance (none: a cloth's vertex), y = flags, z = a cloth vertex's place in the vertex buffer
};
static_assert(sizeof(PhysicsParticle) == 64, "PhysicsParticle: GPUPhysicsParticle");

// MARK: - Math (PhysicsMath)

inline float4 physConj(float4 q) { return float4(-q.xyz, q.w); }
inline float4 physNormalize(float4 q) { float l = length(q); return l > 0.0f ? q / l : float4(0, 0, 0, 1); }
inline float4 physTurn(float4 q, float3 theta) { return physNormalize(q + 0.5f * quatMul(float4(theta, 0.0f), q)); }
inline float3 physInvInertia(float4 q, float3 inv, float3 v) { return quatRotate(q, inv * quatRotate(physConj(q), v)); }
inline float3 physDirection(float3 v) { float l = length(v); return l > 1e-12f ? v / l : float3(0, 1, 0); }

inline float physBox(float3 q, float3 b, float r) {
    float3 e = abs(q) - (b - r);
    return length(max(e, 0.0f)) + min(max(e.x, max(e.y, e.z)), 0.0f) - r;
}
inline float3 physBoxGradient(float3 q, float3 b, float r) {
    float3 e = abs(q) - (b - r);
    float3 s = float3(q.x >= 0.0f ? 1.0f : -1.0f, q.y >= 0.0f ? 1.0f : -1.0f, q.z >= 0.0f ? 1.0f : -1.0f);
    if (e.x > 0.0f || e.y > 0.0f || e.z > 0.0f) return physDirection(max(e, 0.0f) * s);
    if (e.x >= e.y && e.x >= e.z) return float3(s.x, 0, 0);
    return e.y >= e.z ? float3(0, s.y, 0) : float3(0, 0, s.z);
}

// What the narrow phase reads.
struct PhysicsShapes {
    device const PhysicsShape* shapes;
    device const float4*       samples;
    SDFScene                   sdf;
};

inline float physHeightfieldSample(PhysicsShapes w, uint first, int nx, int nz, int a, int b) {
    uint n = uint(clamp(b, 0, nz - 1) * nx + clamp(a, 0, nx - 1));
    return w.samples[first + n / 4u][n % 4u];
}

// A terrain's heightfield (PhysicsWorld.heightfieldHeight): its height under (x, z), bilinear, held at its edges; its
// heights four to a sample from info.w.
inline float physHeightfieldHeight(PhysicsShapes w, PhysicsShape shape, float x, float z) {
    float4 k = shape.params;
    int nx = int(k.w), nz = int(shape.comPosition.x);
    uint first = shape.info.w;
    float gx = clamp((x - k.x) / k.z, 0.0f, float(nx - 1)), gz = clamp((z - k.y) / k.z, 0.0f, float(nz - 1));
    int i = min(int(gx), nx - 2), j = min(int(gz), nz - 2);
    float u = gx - float(i), v = gz - float(j);
    float lo = mix(physHeightfieldSample(w, first, nx, nz, i, j), physHeightfieldSample(w, first, nx, nz, i + 1, j), u);
    float hi = mix(physHeightfieldSample(w, first, nx, nz, i, j + 1), physHeightfieldSample(w, first, nx, nz, i + 1, j + 1), u);
    return mix(lo, hi, v);
}

inline float physDistance(PhysicsShapes w, uint s, float3 p) {
    PhysicsShape shape = w.shapes[s];
    float4 k = shape.params;
    switch (shape.info.x) {
    case PHYS_HEIGHTFIELD: return (p.y - physHeightfieldHeight(w, shape, p.x, p.z)) * shape.comPosition.y;
    case PHYS_SPHERE: return length(p) - k.x;
    case PHYS_CAPSULE: return length(float3(p.x, p.y - min(max(p.y, -k.x), k.x), p.z)) - k.y;
    case PHYS_BOX: return physBox(p, k.xyz, k.w);
    case PHYS_PLANE: return p.y;
    default: {
        float3 q = quatRotate(shape.comRotation, p) + shape.comPosition.xyz;
        return sdfEval(w.sdf, w.sdf.shapes[shape.info.w], q);
    }
    }
}

inline float3 physGradient(PhysicsShapes w, uint s, float3 p) {
    PhysicsShape shape = w.shapes[s];
    float4 k = shape.params;
    switch (shape.info.x) {
    case PHYS_PLANE: return float3(0, 1, 0);
    case PHYS_HEIGHTFIELD: {
        float e = k.z * 0.5f;
        float dx = physHeightfieldHeight(w, shape, p.x + e, p.z) - physHeightfieldHeight(w, shape, p.x - e, p.z);
        float dz = physHeightfieldHeight(w, shape, p.x, p.z + e) - physHeightfieldHeight(w, shape, p.x, p.z - e);
        return normalize(float3(-dx, 2.0f * e, -dz));
    }
    case PHYS_SPHERE: return physDirection(p);
    case PHYS_CAPSULE: return physDirection(float3(p.x, p.y - min(max(p.y, -k.x), k.x), p.z));
    case PHYS_BOX: return physBoxGradient(p, k.xyz, k.w);
    default: break;
    }
    const float3 taps[4] = {float3(1, -1, -1), float3(-1, -1, 1), float3(-1, 1, -1), float3(1, 1, 1)};
    float3 g = float3(0.0f);
    for (uint t = 0; t < 4; ++t) g += taps[t] * physDistance(w, s, p + taps[t] * PHYS_GRADIENT_STEP);
    float l = length(g);
    return l > 0.0f ? g / l : float3(0, 1, 0);
}

struct PhysPose {
    float3 position;
    float4 rotation;
    float3 toBody(float3 p) const { return quatRotate(physConj(rotation), p - position); }
    float3 toWorld(float3 p) const { return position + quatRotate(rotation, p); }
    float3 direction(float3 v) const { return quatRotate(rotation, v); }
};
inline PhysPose physPose(PhysicsBody b) { PhysPose p; p.position = b.position.xyz; p.rotation = b.rotation; return p; }
// PhysicsWorld.between: a pose `alpha` of the way from one to another, the position lerped, the rotation nlerped.
inline PhysPose physBetween(float3 p0, float4 q0, float3 p1, float4 q1, float alpha) {
    float4 q = dot(q0, q1) < 0.0f ? -q1 : q1;
    PhysPose pose;
    pose.position = p0 + (p1 - p0) * alpha;
    pose.rotation = physNormalize(q0 + (q - q0) * alpha);
    return pose;
}

// MARK: - Manifold (PhysicsManifold)

struct PhysCandidate {
    float3 pa, pb, n;
    float  separation, ra, rb;
    float3 middle() const { return (pa - n * ra + pb + n * rb) * 0.5f; }
};

inline float physArea(float3 p0, float3 p1, float3 p2, float3 p3) {
    float a = length_squared(cross(p0 - p1, p2 - p3));
    float b = length_squared(cross(p0 - p2, p1 - p3));
    float c = length_squared(cross(p0 - p3, p1 - p2));
    return max(a, max(b, c));
}

struct PhysManifold {
    PhysCandidate p[4];
    uint count;
    float3 normalSum;
};

inline void physAdd(thread PhysManifold& m, PhysCandidate c, float merge, float margin) {
    m.normalSum += c.n * (margin - c.separation);
    float3 cm = c.middle();
    for (uint i = 0; i < m.count; ++i) {
        if (length_squared(m.p[i].middle() - cm) < merge * merge) {
            if (c.separation < m.p[i].separation) m.p[i] = c;
            return;
        }
    }
    if (m.count < 4) { m.p[m.count++] = c; return; }
    int deepest = -1;
    float depth = c.separation;
    for (int i = 0; i < 4; ++i) if (m.p[i].separation < depth) { depth = m.p[i].separation; deepest = i; }
    float3 q[4] = {m.p[0].middle(), m.p[1].middle(), m.p[2].middle(), m.p[3].middle()};
    int best = -1;
    float bestArea = deepest < 0 ? -1.0f : physArea(q[0], q[1], q[2], q[3]);
    for (int i = 0; i < 4; ++i) {
        if (i == deepest) continue;
        float3 r[4] = {q[0], q[1], q[2], q[3]};
        r[i] = cm;
        float a = physArea(r[0], r[1], r[2], r[3]);
        if (a > bestArea) { bestArea = a; best = i; }
    }
    if (best >= 0) m.p[best] = c;
}

inline void physAgree(thread PhysManifold& m) {
    float l = length(m.normalSum);
    if (!(l > 0.0f)) return;
    float3 n = m.normalSum / l;
    for (uint i = 0; i < m.count; ++i) {
        if (dot(m.p[i].n, n) > 0.5f) {
            m.p[i].n = n;
            m.p[i].separation = dot(m.p[i].pa - m.p[i].pb, n) - m.p[i].ra - m.p[i].rb;
        }
    }
}

inline bool physFlat(uint kind) { return kind == PHYS_BOX || kind == PHYS_SDF; }

// One sample's candidate (PhysicsWorld.collide's first two loops): sample `s` of the body at `on` against the
// distance of the body at `into` (shape `shape`, bounding radius `radius`). `fromA`: the sample is A's.
inline bool physSampleCandidate(PhysicsShapes w, float4 s, PhysPose on, PhysPose into, uint shape, float radius, bool skipReach,
                                float margin, bool fromA, thread PhysCandidate& c) {
    float3 x = on.toWorld(s.xyz);
    float reach = radius + s.w + margin;
    if (!skipReach && length_squared(x - into.position) > reach * reach) return false;
    float3 q = into.toBody(x);
    float d = physDistance(w, shape, q) - s.w;
    if (d >= margin) return false;
    float3 g = into.direction(physGradient(w, shape, q));
    c = fromA ? PhysCandidate{x, x - g * (d + s.w), g, d, s.w, 0.0f} : PhysCandidate{x - g * (d + s.w), x, -g, d, 0.0f, s.w};
    return true;
}

// Every lane takes the candidates the lanes found, in lane order (the samples' order), into its copy of the manifold.
inline void physAddFound(thread PhysManifold& m, bool found, PhysCandidate c, float merge, float margin) {
    ulong bits = ulong(simd_vote::vote_t(simd_ballot(found)));
    while (bits != 0) {
        ushort l = ushort(ctz(bits));
        bits &= bits - 1;
        PhysCandidate x = {simd_broadcast(c.pa, l), simd_broadcast(c.pb, l), simd_broadcast(c.n, l),
                           simd_broadcast(c.separation, l), simd_broadcast(c.ra, l), simd_broadcast(c.rb, l)};
        physAdd(m, x, merge, margin);
    }
}

// The contacts between a and b closer than `margin` (PhysicsWorld.collide), by a SIMD group: its lanes test 32
// samples at a time, and the manifold takes what they found in the samples' order, as the CPU's does one by one.
inline PhysManifold physCollide(PhysicsShapes w, PhysicsBody a, PhysicsBody b, float margin, ushort lane, ushort lanes) {
    uint sa = a.info.x, sb = b.info.x;
    PhysPose pa = physPose(a), pb = physPose(b);
    float ra = a.invInertia.w, rb = b.invInertia.w;
    float merge = 0.05f * min(ra, rb > 0.0f ? rb : ra);
    PhysicsShape shapeA = w.shapes[sa], shapeB = w.shapes[sb];
    bool plane = shapeB.info.x == PHYS_PLANE || shapeB.info.x == PHYS_HEIGHTFIELD;   // (no bounding sphere to reach)
    PhysManifold m;
    m.count = 0;
    m.normalSum = float3(0.0f);

    for (uint base = 0; base < shapeA.info.z; base += lanes) {
        PhysCandidate c;
        bool found = base + lane < shapeA.info.z
            && physSampleCandidate(w, w.samples[shapeA.info.y + base + lane], pa, pb, sb, rb, plane, margin, true, c);
        physAddFound(m, found, c, merge, margin);
    }
    for (uint base = 0; base < shapeB.info.z; base += lanes) {
        PhysCandidate c;
        bool found = base + lane < shapeB.info.z
            && physSampleCandidate(w, w.samples[shapeB.info.y + base + lane], pb, pa, sa, ra, false, margin, false, c);
        physAddFound(m, found, c, merge, margin);
    }
    // (Not for a fractured object's pieces: PhysicsWorld.collide.)
    if (physFlat(shapeA.info.x) && physFlat(shapeB.info.x) && ((a.info.y | b.info.y) & PHYS_PIECE) == 0) {
        float3 start = (pa.position + pb.position) * 0.5f;
        if (m.count > 0) {
            uint deepest = 0;
            for (uint i = 1; i < m.count; ++i) if (m.p[i].separation < m.p[deepest].separation) deepest = i;
            start = m.p[deepest].middle();
        }
        // Lane 0 steps along A's surface into B, lane 1 along B's into A; then they are added in that order.
        PhysCandidate c;
        bool found = false;
        if (lane < 2) {
            uint side = lane;
            PhysPose px = side == 0 ? pa : pb, py = side == 0 ? pb : pa;
            uint sx = side == 0 ? sa : sb, sy = side == 0 ? sb : sa;
            float3 p = start;
            float stepLength = 0.25f * min(ra, rb);
            for (uint k = 0; k < PHYS_REFINE_STEPS; ++k) {
                float3 qx = px.toBody(p);
                p -= px.direction(physGradient(w, sx, qx)) * physDistance(w, sx, qx);
                float3 qy = py.toBody(p);
                p -= py.direction(physGradient(w, sy, qy)) * stepLength;
                stepLength *= 0.6f;
            }
            float3 qx = px.toBody(p);
            p -= px.direction(physGradient(w, sx, qx)) * physDistance(w, sx, qx);
            float3 qy = py.toBody(p);
            float d = physDistance(w, sy, qy);
            if (d < margin) {
                float3 g = py.direction(physGradient(w, sy, qy));
                c = side == 0 ? PhysCandidate{p, p - g * d, g, d, 0.0f, 0.0f} : PhysCandidate{p - g * d, p, -g, d, 0.0f, 0.0f};
                found = true;
            }
        }
        physAddFound(m, found, c, merge, margin);
    }
    physAgree(m);
    return m;
}

// MARK: - Broad phase

inline float physReach(PhysicsBody b, constant PhysicsParams& p) {
    return b.invInertia.w + min(length(b.velocity.xyz), p.sleep.w) * p.grid.w + p.grid.y;
}
inline int3 physCell(float3 x, float size) { return int3(floor(x / size)); }
inline uint physHash(int3 c, uint buckets) {
    return ((uint(c.x) * 73856093u) ^ (uint(c.y) * 19349663u) ^ (uint(c.z) * 83492791u)) & (buckets - 1u);
}

// The start: a scene's first step, or a replay from it.
kernel void physicsResetKernel(constant PhysicsParams&       p                [[buffer(0)]],
                               device const PhysicsBody*     initial          [[buffer(1)]],
                               device PhysicsBody*           bodies           [[buffer(2)]],
                               device uint*                  wake             [[buffer(3)]],
                               device float4*                lastPose         [[buffer(4)]],
                               device const PhysicsParticle* initialParticles [[buffer(5)]],
                               device PhysicsParticle*       particles        [[buffer(6)]],
                               device float4*                lastParticle     [[buffer(7)]],
                               device PhysicsFleshHeader*    flesh            [[buffer(8)]],
                               uint i [[thread_position_in_grid]])
{
    if (i == 0) flesh->more.z = 0;   // the kinematic bodies' clock
    if (i < p.counts.x) {
        bodies[i] = initial[i];
        wake[i] = 0;
        lastPose[2 * i] = float4(initial[i].position.xyz, 0.0f);
        lastPose[2 * i + 1] = initial[i].rotation;
    }
    if (i < p.particles.x) {
        particles[i] = initialParticles[i];
        lastParticle[i] = float4(initialParticles[i].position.xyz, 0.0f);
    }
}

kernel void physicsClearKernel(constant PhysicsParams& p          [[buffer(0)]],
                               device atomic_uint*     heads      [[buffer(1)]],
                               device atomic_uint*     particleHeads [[buffer(3)]],
                               uint h [[thread_position_in_grid]])
{
    if (h < p.counts.w) atomic_store_explicit(&heads[h], PHYS_NONE, memory_order_relaxed);
    if (h < p.particles.y) atomic_store_explicit(&particleHeads[h], PHYS_NONE, memory_order_relaxed);
}

kernel void physicsInsertKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                device const PhysicsBody* bodies [[buffer(1)]],
                                device atomic_uint*       heads  [[buffer(2)]],
                                device uint*              next   [[buffer(3)]],
                                uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x || (bodies[i].info.y & PHYS_DISABLED) != 0) return;   // (in no cell: nothing finds it)
    uint h = physHash(physCell(bodies[i].position.xyz, p.grid.x), p.counts.w);
    next[i] = atomic_exchange_explicit(&heads[h], i, memory_order_relaxed);
}

// With fractured objects, the bodies' grid in levels (PhysicsLevels, PhysicsCPU.broadPhase): level l's cells are
// `first` x 2^l a side, a body in the first whose cells are twice the most it reaches in a step; one too big for the
// last in `big`. `levels`: x = the levels with bodies (bits), y = the big ones, z = `first`'s bits.
constant uint PHYS_LEVELS = 12;

// (The most a body of radius r reaches in a step: physReach at the cell speed.)
inline uint physLevel(float r, float first, constant PhysicsParams& p) {
    float need = 2.0f * (r + p.sleep.w * p.grid.w + p.grid.y);
    uint level = 0;
    while (level < PHYS_LEVELS && first * float(1u << level) < need) ++level;
    return level;
}
inline uint physLevelHash(int3 c, uint level, uint buckets) {
    return ((uint(c.x) * 73856093u) ^ (uint(c.y) * 19349663u) ^ (uint(c.z) * 83492791u) ^ (level * 1640531527u)) & (buckets - 1u);
}

// A body that won't move this step unless something wakes it: asleep, or held where it is (not kinematic).
inline bool physQuiet(PhysicsBody b) {
    return (b.info.y & PHYS_KINEMATIC) == 0 && ((b.info.y & PHYS_ASLEEP) != 0 || b.position.w == 0.0f);
}

// `hot`: a bit a cell of a coarse grid (cells PHYS_HOT_CELLS of the first level's a side, hashed into 32 bits a
// bucket), set for each cell a body that isn't quiet reaches (physicsFractureInsertKernel: the box of its reach), so
// that a quiet body none of whose cells is set keeps its partners (physPairs). Two bodies whose reaches meet have boxes
// that share a cell. levels.w: one reached more than PHYS_HOT_MOST cells (then no quiet body keeps them).
constant float PHYS_HOT_CELLS = 4.0f;
constant uint PHYS_HOT_MOST = 512;

inline uint physHotBit(int3 c, constant PhysicsParams& p) { return physLevelHash(c, PHYS_LEVELS + 1, 32u * p.counts.w); }

// The coarse cells of body b's reach r (lo, hi), and whether there are few enough to mark.
inline bool physHotCells(float3 x, float r, float first, thread int3& lo, thread int3& hi) {
    float size = first * PHYS_HOT_CELLS;
    lo = physCell(x - r, size);
    hi = physCell(x + r, size);
    int3 n = hi - lo + 1;
    return uint(n.x) * uint(n.y) * uint(n.z) <= PHYS_HOT_MOST;
}
kernel void physicsFractureClearKernel(constant PhysicsParams& p      [[buffer(0)]],
                                       device uint*            heads  [[buffer(1)]],
                                       device uint4*           levels [[buffer(2)]],
                                       device uint*            hot    [[buffer(3)]],
                                       device uint*            list   [[buffer(4)]],   // (physicsNarrowListKernel's count)
                                       device uint*            looking [[buffer(5)]],  // (physicsPairsKeepKernel's)
                                       uint i [[thread_position_in_grid]])
{
    if (i < p.counts.w) { heads[i] = PHYS_NONE; hot[i] = 0; }
    if (i == 0) { levels[0].x = 0; levels[0].y = 0; levels[0].w = 0; list[0] = 0; looking[0] = 0; }
}

kernel void physicsFractureInsertKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                        device const PhysicsBody* bodies [[buffer(1)]],
                                        device atomic_uint*       heads  [[buffer(2)]],
                                        device uint*              next   [[buffer(3)]],
                                        device atomic_uint*       levels [[buffer(4)]],   // (uint4: x, y, z)
                                        device uint*              big    [[buffer(5)]],
                                        device uint*              hot    [[buffer(6)]],
                                        uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x || (bodies[i].info.y & PHYS_DISABLED) != 0) return;
    bool quiet = physQuiet(bodies[i]);
    float first = as_type<float>(atomic_load_explicit(&levels[2], memory_order_relaxed));
    if (!quiet) {
        int3 lo, hi;
        if (!physHotCells(bodies[i].position.xyz, physReach(bodies[i], p), first, lo, hi)) {
            atomic_fetch_or_explicit(&levels[3], 1u, memory_order_relaxed);
        } else {
            device atomic_uint* bits = (device atomic_uint*)hot;
            for (int cz = lo.z; cz <= hi.z; ++cz)
                for (int cy = lo.y; cy <= hi.y; ++cy)
                    for (int cx = lo.x; cx <= hi.x; ++cx) {
                        uint bit = physHotBit(int3(cx, cy, cz), p);
                        atomic_fetch_or_explicit(&bits[bit >> 5], 1u << (bit & 31u), memory_order_relaxed);
                    }
        }
    }
    uint level = physLevel(bodies[i].invInertia.w, first, p);
    if (level >= PHYS_LEVELS) { big[atomic_fetch_add_explicit(&levels[1], 1u, memory_order_relaxed)] = i; return; }
    atomic_fetch_or_explicit(&levels[0], 1u << level, memory_order_relaxed);
    uint h = physLevelHash(physCell(bodies[i].position.xyz, first * float(1u << level)), level, p.counts.w);
    next[i] = atomic_exchange_explicit(&heads[h], i, memory_order_relaxed);
}

// Into a particle's colliders, kept sorted (statics first), the lowest `capacity` of them.
inline void physKeep(thread uint* keys, thread uint& count, uint partner, uint capacity = PHYS_PAIRS) {
    uint key = partner ^ PHYS_STATIC;
    if (count == capacity && key >= keys[count - 1]) return;
    uint at = count;
    while (at > 0 && keys[at - 1] > key) --at;
    if (at > 0 && keys[at - 1] == key) return;   // met through two cells of the same bucket
    uint end = min(count, capacity - 1);
    for (uint k = end; k > at; --k) keys[k] = keys[k - 1];
    keys[at] = key;
    count = min(count + 1, capacity);
}

// PhysicsWorld.distance2: fused the same way, so the partners sort the same on both.
inline float physDistance2(float3 a, float3 b) {
    float3 d = a - b;
    return fma(d.z, d.z, fma(d.y, d.y, d.x * d.x));
}

// Into a body's partners, kept nearest first (statics, at -1, before all; the lower first of equals), the nearest
// PHYS_PAIRS of them (PhysicsCPU.broadPhase).
inline void physKeepNearest(thread float* d2s, thread uint* ids, thread uint& count, float d2, uint id) {
    if (count == PHYS_PAIRS && !(d2 < d2s[count - 1] || (d2 == d2s[count - 1] && id < ids[count - 1]))) return;
    uint at = count;
    while (at > 0 && (d2 < d2s[at - 1] || (d2 == d2s[at - 1] && id < ids[at - 1]))) --at;
    if (at > 0 && d2s[at - 1] == d2 && ids[at - 1] == id) return;   // met through two cells of the same bucket
    for (uint k = min(count, PHYS_PAIRS - 1); k > at; --k) { d2s[k] = d2s[k - 1]; ids[k] = ids[k - 1]; }
    d2s[at] = d2;
    ids[at] = id;
    count = min(count + 1, PHYS_PAIRS);
}

// PhysicsWorld.boxGap: how far apart two bodies' boxes are (each grown by its margin), along the 15 axes that could
// part them; negative when they overlap.
inline float physBoxGap(PhysicsBody a, float4 ca, float4 ha, float ma, PhysicsBody b, float4 cb, float4 hb, float mb) {
    float3 ax[3] = {quatRotate(a.rotation, float3(1, 0, 0)), quatRotate(a.rotation, float3(0, 1, 0)), quatRotate(a.rotation, float3(0, 0, 1))};
    float3 bx[3] = {quatRotate(b.rotation, float3(1, 0, 0)), quatRotate(b.rotation, float3(0, 1, 0)), quatRotate(b.rotation, float3(0, 0, 1))};
    float3 ea = ha.xyz + ma, eb = hb.xyz + mb;
    float3 t = (b.position.xyz + quatRotate(b.rotation, cb.xyz)) - (a.position.xyz + quatRotate(a.rotation, ca.xyz));
    float gap = -INFINITY;
    for (uint k = 0; k < 15; ++k) {
        float3 l = k < 3 ? ax[k] : k < 6 ? bx[k - 3] : cross(ax[(k - 6) / 3], bx[(k - 6) % 3]);
        if (k >= 6) {
            float n = length(l);
            if (!(n > 1e-4f)) continue;
            l /= n;
        }
        float ra = ea.x * abs(dot(ax[0], l)) + ea.y * abs(dot(ax[1], l)) + ea.z * abs(dot(ax[2], l));
        float rb = eb.x * abs(dot(bx[0], l)) + eb.y * abs(dot(bx[1], l)) + eb.z * abs(dot(bx[2], l));
        gap = max(gap, abs(dot(t, l)) - ra - rb);
    }
    return gap;
}

// Body i's partners. `boxes` (with fractured objects: PhysicsWorld.shapeBoxes): only those whose boxes overlap,
// nearest by the gap between them, not by their centres (PhysicsCPU.broadPhase): a heap's flat pieces have spheres
// far bigger than they are, more of them overlap than PHYS_PAIRS, and a pebble on a slab's end lost its contact.
// Body j as body i's partner (physPairs), if their spheres meet (by their boxes: `boxes`).
inline void physConsider(constant PhysicsParams& p, device const PhysicsBody* bodies, PhysicsBody b, uint i, float3 x, float r,
                         uint j, device const float4* boxes, thread float* d2s, thread uint* ids, thread uint& count) {
    if (j == i) return;
    PhysicsBody o = bodies[j];
    if (b.info.w == j + 1 || o.info.w == i + 1) return;   // joined: PhysicsWorld.joined
    if ((b.info.y & o.info.y & PHYS_KINEMATIC) != 0) return;   // neither gives
    if (physHeld(b) && physHeld(o)) return;                    // two anchored pieces
    float reach = r + physReach(o, p);
    float d2 = physDistance2(o.position.xyz, x);
    if (!(d2 < reach * reach)) return;
    if (boxes == nullptr) { physKeepNearest(d2s, ids, count, d2, j); return; }
    uint sa = b.info.x, sb = o.info.x;
    float gap = physBoxGap(b, boxes[2 * sa], boxes[2 * sa + 1], r - b.invInertia.w,
                           o, boxes[2 * sb], boxes[2 * sb + 1], physReach(o, p) - o.invInertia.w);
    if (gap < 0.0f) physKeepNearest(d2s, ids, count, gap, j);
}

// With fractured objects, a quiet body keeps last step's partners while nothing in reach moves (no bit of its cells in
// `hot`) and they are all as they were: quiet, there. Nothing moved, so it would find the same: most of a settled heap.
inline bool physKeepsPartners(constant PhysicsParams& p, device const PhysicsBody* bodies, device const PhysicsPair* pairs,
                              device const uint* counts, uint i, device const uint4* levels, device const uint* hot) {
    PhysicsBody b = bodies[i];
    if (!physQuiet(b) || levels[0].w != 0 || physLevel(b.invInertia.w, as_type<float>(levels[0].z), p) >= PHYS_LEVELS) return false;
    for (uint k = 0; k < counts[i]; ++k) {
        uint code = pairs[i * PHYS_PAIRS + k].partner;
        if ((code & PHYS_STATIC) != 0) continue;
        PhysicsBody o = bodies[code];
        if (!physQuiet(o) || (o.info.y & PHYS_DISABLED) != 0) return false;
    }
    int3 lo, hi;
    if (!physHotCells(b.position.xyz, physReach(b, p), as_type<float>(levels[0].z), lo, hi)) return false;
    for (int cz = lo.z; cz <= hi.z; ++cz)
        for (int cy = lo.y; cy <= hi.y; ++cy)
            for (int cx = lo.x; cx <= hi.x; ++cx) {
                uint bit = physHotBit(int3(cx, cy, cz), p);
                if ((hot[bit >> 5] & (1u << (bit & 31u))) != 0) return false;
            }
    return true;
}

// Into body b's partners, the statics its reach r meets (from `from`, every `step`th): before every body (at -1, or
// by their boxes' gap at -inf).
inline void physStaticPartners(constant PhysicsParams& p, device const PhysicsBody* statics, device const float4* bounds,
                               device const PhysicsShape* shapes, PhysicsBody b, float3 x, float r, bool byGap,
                               uint from, uint step, thread float* d2s, thread uint* ids, thread uint& count) {
    if ((b.info.y & PHYS_KINEMATIC) != 0) return;
    for (uint s = from; s < p.counts.y; s += step) {
        PhysicsBody st = statics[s];
        bool touches;
        if (shapes[st.info.x].info.x == PHYS_PLANE) {
            touches = dot(x - st.position.xyz, quatRotate(st.rotation, float3(0, 1, 0))) < r;
        } else {
            float3 nearest = clamp(x, bounds[2 * s].xyz, bounds[2 * s + 1].xyz);
            touches = length_squared(x - nearest) < r * r;
        }
        if (touches) physKeepNearest(d2s, ids, count, byGap ? -INFINITY : -1.0f, s | PHYS_STATIC);
    }
}

inline void physPairs(constant PhysicsParams& p, device const PhysicsBody* bodies, device const PhysicsBody* statics,
                      device const float4* bounds, device const PhysicsShape* shapes, device const uint* heads,
                      device const uint* next, device PhysicsPair* pairs, device uint* counts, uint i)
{
    if (i >= p.counts.x) return;
    PhysicsBody b = bodies[i];
    if ((b.info.y & PHYS_DISABLED) != 0) { counts[i] = 0; return; }
    float3 x = b.position.xyz;
    float r = physReach(b, p);

    float d2s[PHYS_PAIRS];
    uint ids[PHYS_PAIRS];
    uint count = 0;
    physStaticPartners(p, statics, bounds, shapes, b, x, r, false, 0, 1, d2s, ids, count);
    int3 c = physCell(x, p.grid.x);
    for (int dz = -1; dz <= 1; ++dz)
        for (int dy = -1; dy <= 1; ++dy)
            for (int dx = -1; dx <= 1; ++dx)
                for (uint j = heads[physHash(c + int3(dx, dy, dz), p.counts.w)]; j != PHYS_NONE; j = next[j])
                    physConsider(p, bodies, b, i, x, r, j, nullptr, d2s, ids, count);
    counts[i] = count;
    for (uint k = 0; k < count; ++k) {
        PhysicsPair pair = {ids[k], 0, 0, 0};
        pairs[i * PHYS_PAIRS + k] = pair;
    }
}

kernel void physicsPairsKernel(constant PhysicsParams&   p        [[buffer(0)]],
                               device const PhysicsBody* bodies   [[buffer(1)]],
                               device const PhysicsBody* statics  [[buffer(2)]],
                               device const float4*      bounds   [[buffer(3)]],   // per static: lo, hi
                               device const PhysicsShape* shapes  [[buffer(4)]],
                               device const uint*        heads    [[buffer(5)]],
                               device const uint*        next     [[buffer(6)]],
                               device PhysicsPair*       pairs    [[buffer(7)]],
                               device uint*              counts   [[buffer(8)]],
                               uint i [[thread_position_in_grid]])
{
    physPairs(p, bodies, statics, bounds, shapes, heads, next, pairs, counts, i);
}

// ...with fractured objects: by their boxes, through the levelled grid (PhysicsCPU.partners): each level's cells
// within reach, and the big bodies; a big body looks at every body. The same partners as one grid sized by the
// largest body. A SIMD group a body that looks (physicsPairsKeepKernel's list): its lanes split the cells, the big
// bodies and the statics, each keeping its nearest, and the group takes the nearest PHYS_PAIRS of all of theirs, the
// same as one thread would find. One thread a body waited on the slowest: a slab under a heap, a big body.
kernel void physicsFracturePairsKernel(constant PhysicsParams&   p        [[buffer(0)]],
                                       device const PhysicsBody* bodies   [[buffer(1)]],
                                       device const PhysicsBody* statics  [[buffer(2)]],
                                       device const float4*      bounds   [[buffer(3)]],
                                       device const PhysicsShape* shapes  [[buffer(4)]],
                                       device const uint*        heads    [[buffer(5)]],
                                       device const uint*        next     [[buffer(6)]],
                                       device PhysicsPair*       pairs    [[buffer(7)]],
                                       device uint*              counts   [[buffer(8)]],
                                       device const float4*      boxes    [[buffer(9)]],   // per shape: centre, half extents
                                       device const uint4*       levels   [[buffer(10)]],  // the levelled grid (physicsFractureInsertKernel):
                                       device const uint*        big      [[buffer(11)]],  // heads and next are its
                                       device const uint*        list     [[buffer(13)]],  // the bodies that look (physicsPairsKeepKernel)
                                       uint t [[thread_position_in_grid]],
                                       ushort lane [[thread_index_in_simdgroup]],
                                       ushort lanes [[threads_per_simdgroup]])
{
    if (t / lanes >= list[0]) return;   // (the whole group)
    uint i = list[1 + t / lanes];
    PhysicsBody b = bodies[i];
    float3 x = b.position.xyz;
    float r = physReach(b, p);

    float d2s[PHYS_PAIRS];
    uint ids[PHYS_PAIRS];
    uint count = 0;
    physStaticPartners(p, statics, bounds, shapes, b, x, r, true, lane, lanes, d2s, ids, count);
    uint4 lv = levels[0];
    float first = as_type<float>(lv.z);
    if (physLevel(b.invInertia.w, first, p) >= PHYS_LEVELS) {
        for (uint j = lane; j < p.counts.x; j += lanes)
            if ((bodies[j].info.y & PHYS_DISABLED) == 0) physConsider(p, bodies, b, i, x, r, j, boxes, d2s, ids, count);
    } else {
        uint from = lane;   // (each level's cells, in order across the lanes: from the lane after the last level's)
        for (uint used = lv.x; used != 0; used &= used - 1) {
            uint level = ctz(used);
            float size = first * float(1u << level), far = (r + size * 0.5f) * 1.0001f + 1e-4f;
            int3 lo = physCell(x - far, size), n = physCell(x + far, size) - lo + 1;
            uint cells = uint(n.x) * uint(n.y) * uint(n.z), c = from;
            for (; c < cells; c += lanes) {
                int3 at = lo + int3(c % uint(n.x), (c / uint(n.x)) % uint(n.y), c / (uint(n.x) * uint(n.y)));
                for (uint j = heads[physLevelHash(at, level, p.counts.w)]; j != PHYS_NONE; j = next[j])
                    physConsider(p, bodies, b, i, x, r, j, boxes, d2s, ids, count);
            }
            from = c - cells;
        }
        for (uint k = lane; k < lv.y; k += lanes) physConsider(p, bodies, b, i, x, r, big[k], boxes, d2s, ids, count);
    }
    // The nearest of the lanes' (each sorted, none twice; a body met through two cells of a bucket can be in two
    // lanes': both drop it), the lower first of equals.
    uint taken = 0, found = 0;
    for (; found < PHYS_PAIRS; ++found) {
        float d2 = taken < count ? d2s[taken] : INFINITY;
        uint id = taken < count ? ids[taken] : PHYS_NONE;
        float nearest = simd_min(d2);
        if (nearest == INFINITY) break;
        uint lowest = simd_min(d2 == nearest ? id : PHYS_NONE);
        if (d2 == nearest && id == lowest) ++taken;
        if (lane == 0) {
            PhysicsPair pair = {lowest, 0, 0, 0};
            pairs[i * PHYS_PAIRS + found] = pair;
        }
    }
    if (lane == 0) counts[i] = found;
}

// Which bodies look for partners this step (the rest keep theirs: physKeepsPartners), into `list` after its count
// (cleared with the grid); a disabled one has none.
kernel void physicsPairsKeepKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                   device const PhysicsBody* bodies [[buffer(1)]],
                                   device const PhysicsPair* pairs  [[buffer(7)]],
                                   device uint*              counts [[buffer(8)]],
                                   device const uint4*       levels [[buffer(10)]],
                                   device const uint*        hot    [[buffer(12)]],
                                   device atomic_uint*       list   [[buffer(13)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    if ((bodies[i].info.y & PHYS_DISABLED) != 0) { counts[i] = 0; return; }
    if (physKeepsPartners(p, bodies, pairs, counts, i, levels, hot)) return;
    ((device uint*)list)[1 + atomic_fetch_add_explicit(&list[0], 1u, memory_order_relaxed)] = i;
}

inline bool physMoves(PhysicsBody b) { return b.position.w > 0.0f && (b.info.y & (PHYS_ASLEEP | PHYS_DISABLED)) == 0; }

// PhysicsCPU.stirs: body b moves fast enough to wake what it touches.
inline bool physStirs(PhysicsBody b, constant PhysicsParams& p) {
    if ((b.info.y & PHYS_KINEMATIC) != 0) return length(b.velocity.xyz) > p.rolling.z || length(b.angular.xyz) * PHYS_GYRATION > p.rolling.w;
    if (!physMoves(b)) return false;
    if (length(b.velocity.xyz) > p.rolling.z) return true;
    float rate = length(b.angular.xyz);
    if (!(rate > 1e-9f)) return false;
    float3 k = b.angular.xyz / rate;
    float w = dot(k, physInvInertia(b.rotation, b.invInertia.xyz, k));   // physTurnWeight, for a body that moves
    return w > 0.0f && rate * min(sqrt(b.position.w / w), PHYS_GYRATION) > p.rolling.w;
}

// With fractured objects (PhysicsWorld.fallen, rubbleWake): rubble is a piece more than this from where it began.
constant float PHYS_FALLEN = 0.5f, PHYS_RUBBLE_WAKE = 10.0f;

// PhysicsCPU.rubble: body b (its first position `initial`) is a piece that came down.
inline bool physRubble(PhysicsBody b, float4 initial) {
    return (b.info.y & PHYS_PIECE) != 0 && physDistance2(b.position.xyz, initial.xyz) > PHYS_FALLEN * PHYS_FALLEN;
}

// PhysicsCPU.rubbleStirs: moving body o, which went at `motion` over the last step, wakes a sleeper it touches.
inline bool physRubbleStirs(PhysicsBody o, float4 motion, bool rubble, bool below, constant PhysicsParams& p) {
    if (!physMoves(o) || !(motion.x > p.rolling.z || motion.y > p.rolling.w)) return false;
    return !rubble || (below && motion.w != 0.0f) || motion.z != 0.0f || motion.x > PHYS_RUBBLE_WAKE * p.rolling.z
        || motion.y > PHYS_RUBBLE_WAKE * p.rolling.w;
}

// Each entry's owner (PhysicsCPU.link), and whether the body wakes (PhysicsCPU.wake): something it touches stirs.
// `oneSided` (with fractured objects): a pair only one of its bodies lists (the other's list is full: a slab in a
// heap touches more pieces than it has room for) is that one's, marked to be solved one after another after the
// colours (PhysicsCPU.link); without it, the piece sank into the slab and was pushed out again, and the heap stirred.
// With fractured objects (`sleep`: each body's sleep state, physSettleHeap), by its partners' motion over the last
// step, rubble only for a hit or a partner moving on (PhysicsCPU.wake).
inline void physLink(constant PhysicsParams& p, device const PhysicsBody* bodies, device PhysicsPair* pairs,
                     device const uint* counts, device uint* wake, uint i, bool oneSided, device const float4* sleep)
{
    if (i >= p.counts.x) return;
    bool asleep = (bodies[i].info.y & PHYS_ASLEEP) != 0, wakes = false;
    bool rubble = oneSided && asleep && physRubble(bodies[i], sleep[4 * i + 3]);
    for (uint n = 0; n < counts[i]; ++n) {
        uint e = i * PHYS_PAIRS + n, partner = pairs[e].partner;
        if (asleep && !wakes && (partner & PHYS_STATIC) == 0) {
            PhysicsBody o = bodies[partner];
            wakes = oneSided && (o.info.y & PHYS_KINEMATIC) == 0
                ? physRubbleStirs(o, sleep[4 * partner + 2], rubble, o.position.y < bodies[i].position.y, p) : physStirs(o, p);
        }
        if (oneSided) pairs[e].pad = PHYS_NONE;
        if ((partner & PHYS_STATIC) != 0) { pairs[e].link = e; continue; }
        if (partner > i) {   // the owner keeps it only if the partner has it too (PhysicsCPU.link)
            uint link = PHYS_NONE;
            for (uint m = 0; m < counts[partner]; ++m) {
                if (pairs[partner * PHYS_PAIRS + m].partner == i) { link = e; break; }
            }
            if (oneSided && link == PHYS_NONE) { link = e; pairs[e].pad = PHYS_ONE_SIDED; }
            pairs[e].link = link;
            continue;
        }
        uint link = PHYS_NONE;
        for (uint m = 0; m < counts[partner]; ++m) {
            if (pairs[partner * PHYS_PAIRS + m].partner == i) { link = partner * PHYS_PAIRS + m; break; }
        }
        if (oneSided && link == PHYS_NONE) { link = e; pairs[e].pad = PHYS_ONE_SIDED; }
        pairs[e].link = link;
    }
    wake[i] = wakes ? 1u : 0u;
}

// A stepper world's waking, after the link kernel and before the step (PhysicsWorld.wake, as the CPU's beginStep
// leaves the flags for the stepper; the solver's substeps do it in physIntegrate). The held body is the stepper's.
kernel void physicsWakeKernel(constant PhysicsParams& p      [[buffer(0)]],
                              device PhysicsBody*     bodies [[buffer(1)]],
                              device uint*            wake   [[buffer(4)]],
                              uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x || wake[i] == 0) return;
    bodies[i].info.y &= ~PHYS_ASLEEP;
    bodies[i].prevPosition.w = 0.0f;
    wake[i] = 0;
}

kernel void physicsLinkKernel(constant PhysicsParams&   p      [[buffer(0)]],
                              device const PhysicsBody* bodies [[buffer(1)]],
                              device PhysicsPair*       pairs  [[buffer(2)]],
                              device const uint*        counts [[buffer(3)]],
                              device uint*              wake   [[buffer(4)]],
                              uint i [[thread_position_in_grid]])
{
    physLink(p, bodies, pairs, counts, wake, i, false, nullptr);
}

// ...with fractured objects: one-sided pairs kept.
kernel void physicsFractureLinkKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                      device const PhysicsBody* bodies [[buffer(1)]],
                                      device PhysicsPair*       pairs  [[buffer(2)]],
                                      device const uint*        counts [[buffer(3)]],
                                      device uint*              wake   [[buffer(4)]],
                                      device const float4*      sleep  [[buffer(5)]],
                                      uint i [[thread_position_in_grid]])
{
    physLink(p, bodies, pairs, counts, wake, i, true, sleep);
}

inline PhysicsBody physPartner(uint code, device const PhysicsBody* bodies, device const PhysicsBody* statics) {
    return (code & PHYS_STATIC) != 0 ? statics[code & ~PHYS_STATIC] : bodies[code];
}

// MARK: - Particles' broad phase

constant uint PHYS_NEIGHBOURS = 16, PHYS_COLLIDERS = 8;   // PhysicsWorld.maxNeighbours, maxColliders

// PhysicsWorld.meets: not a cloth's, nor two of one soft body's.
inline bool physMeets(PhysicsParticle q, PhysicsParticle o) {
    return ((q.info.y | o.info.y) & PHYS_CLOTH) == 0 && !((q.info.y & o.info.y & PHYS_SOFT) != 0 && q.info.w == o.info.w);
}

inline float physParticleReach(PhysicsParticle q, constant PhysicsParams& p) {
    return q.position.w + min(length(q.velocity.xyz), p.particleGrid.y) * p.grid.w + p.grid.y;
}

kernel void physicsParticleInsertKernel(constant PhysicsParams&       p         [[buffer(0)]],
                                        device const PhysicsParticle* particles [[buffer(1)]],
                                        device atomic_uint*           heads     [[buffer(2)]],
                                        device uint*                  next      [[buffer(3)]],
                                        uint i [[thread_position_in_grid]])
{
    if (i >= p.particles.x) return;
    uint h = physHash(physCell(particles[i].position.xyz, p.particleGrid.x), p.particles.y);
    next[i] = atomic_exchange_explicit(&heads[h], i, memory_order_relaxed);
}

// PhysicsCPU.particleBroadPhase: the nearest neighbours (the lower first of equals), and the colliders through the
// bodies' grid (whose cells hold any body a particle's reach can meet in the 27 around it) and the statics.
kernel void physicsParticleNeighboursKernel(constant PhysicsParams&       p          [[buffer(0)]],
                                            device const PhysicsParticle* particles  [[buffer(1)]],
                                            device const uint*            heads      [[buffer(2)]],
                                            device const uint*            next       [[buffer(3)]],
                                            device uint*                  neighbours [[buffer(4)]],
                                            device uint*                  counts     [[buffer(5)]],
                                            device const PhysicsBody*     bodies     [[buffer(6)]],
                                            device const PhysicsBody*     statics    [[buffer(7)]],
                                            device const float4*          bounds     [[buffer(8)]],
                                            device const PhysicsShape*    shapes     [[buffer(9)]],
                                            device const uint*            bodyHeads  [[buffer(10)]],
                                            device const uint*            bodyNext   [[buffer(11)]],
                                            device uint*                  colliders  [[buffer(12)]],
                                            device uint*                  colliderCounts [[buffer(13)]],
                                            uint i [[thread_position_in_grid]])
{
    if (i >= p.particles.x) return;
    PhysicsParticle q = particles[i];
    float3 x = q.position.xyz;
    float r = physParticleReach(q, p);
    float d2s[PHYS_NEIGHBOURS];
    uint ids[PHYS_NEIGHBOURS];
    uint count = 0;
    int3 c = physCell(x, p.particleGrid.x);
    for (int dz = -1; dz <= 1; ++dz) {
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                for (uint j = heads[physHash(c + int3(dx, dy, dz), p.particles.y)]; j != PHYS_NONE; j = next[j]) {
                    if (j == i) continue;
                    PhysicsParticle o = particles[j];
                    if (!physMeets(q, o)) continue;   // cloths only meet colliders, a soft body not itself
                    float reach = r + physParticleReach(o, p);
                    float d2 = length_squared(o.position.xyz - x);
                    if (!(d2 < reach * reach)) continue;
                    if (count == PHYS_NEIGHBOURS && !(d2 < d2s[count - 1] || (d2 == d2s[count - 1] && j < ids[count - 1]))) continue;
                    uint at = count;
                    while (at > 0 && (d2 < d2s[at - 1] || (d2 == d2s[at - 1] && j < ids[at - 1]))) --at;
                    if (at > 0 && d2s[at - 1] == d2 && ids[at - 1] == j) continue;   // through two cells of one bucket
                    for (uint k = min(count, PHYS_NEIGHBOURS - 1); k > at; --k) { d2s[k] = d2s[k - 1]; ids[k] = ids[k - 1]; }
                    d2s[at] = d2;
                    ids[at] = j;
                    count = min(count + 1, PHYS_NEIGHBOURS);
                }
            }
        }
    }
    counts[i] = count;
    for (uint k = 0; k < count; ++k) neighbours[i * PHYS_NEIGHBOURS + k] = ids[k];

    uint keys[PHYS_COLLIDERS];
    uint touching = 0;
    for (uint s = 0; s < p.counts.y; ++s) {
        PhysicsBody st = statics[s];
        bool touches;
        if (shapes[st.info.x].info.x == PHYS_PLANE) {
            touches = dot(x - st.position.xyz, quatRotate(st.rotation, float3(0, 1, 0))) < r;
        } else {
            float3 nearest = clamp(x, bounds[2 * s].xyz, bounds[2 * s + 1].xyz);
            touches = length_squared(x - nearest) < r * r;
        }
        if (touches) physKeep(keys, touching, s | PHYS_STATIC, PHYS_COLLIDERS);
    }
    uint own = q.info.z >> 8, owned = (q.info.y & PHYS_SOFT) != 0 ? q.info.z & 0xFFu : 0u;
    if (p.counts.x > 0) {
        int3 cb = physCell(x, p.grid.x);
        for (int dz = -1; dz <= 1; ++dz) {
            for (int dy = -1; dy <= 1; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    for (uint j = bodyHeads[physHash(cb + int3(dx, dy, dz), p.counts.w)]; j != PHYS_NONE; j = bodyNext[j]) {
                        if (j - own < owned) continue;   // a figure's flesh and skin don't meet its own bones
                        PhysicsBody b = bodies[j];
                        float reach = r + physReach(b, p);
                        if (length_squared(b.position.xyz - x) < reach * reach) physKeep(keys, touching, j, PHYS_COLLIDERS);
                    }
                }
            }
        }
    }
    colliderCounts[i] = touching;
    for (uint k = 0; k < touching; ++k) colliders[i * PHYS_COLLIDERS + k] = keys[k] ^ PHYS_STATIC;
}

// A run of a step's substeps (PhysicsGPU.Group): the narrow phase runs before each.
struct PhysicsGroup {
    uint first, count;   // its substeps
    uint last;           // 1: the step's last run, which settles
    uint wide;           // 1: the pairs were coloured across the GPU (physicsColour*Kernel), not by the threadgroup
};

// A SIMD group per entry: an owned entry's contacts (PhysicsCPU.narrowPhase), at the start of a step and again every
// PhysicsWorld.contactRefresh substeps. The entry is the same for all of a
// group's lanes, so a group that has nothing to do leaves together.
inline void physNarrowEntry(constant PhysicsParams& p, device const PhysicsBody* bodies, device const PhysicsBody* statics,
                           device const PhysicsShape* shapes, device const float4* samples, device const SDFScene& sdf,
                           device PhysicsPair* pairs, device const uint* counts, device PhysicsContact* contacts,
                           constant PhysicsGroup& group, device const uint* weldStarts, device const uint2* weldList,
                           device const PhysicsFractureWeld* welds, uint t, ushort lane, ushort lanes)
{
    uint e = t / lanes, i = e / PHYS_PAIRS, n = e % PHYS_PAIRS;
    if (i >= p.counts.x || n >= counts[i] || pairs[e].link != e) return;
    PhysicsBody a = bodies[i], b = physPartner(pairs[e].partner, bodies, statics);
    // A refresh: the coloured pairs (with contacts at the step's start) of which a body moves.
    if (group.first > 0 && (pairs[e].pad == PHYS_NONE || (!physMoves(a) && !physMoves(b)))) return;
    // Two welded pieces: the weld is the pair's one contact (PhysicsWorld.liveWeld, weldContact).
    uint code = pairs[e].partner;
    if ((code & PHYS_STATIC) == 0 && (a.info.y & b.info.y & PHYS_PIECE) != 0) {
        uint weld = PHYS_NONE;
        for (uint k = weldStarts[i], end = weldStarts[i + 1]; k < end; ++k) {
            if (weldList[k].x != code) continue;
            if (welds[weldList[k].y].info.z == 0) weld = weldList[k].y;
            break;
        }
        if (weld != PHYS_NONE) {
            if (lane == 0) {
                pairs[e].contacts = 1;
                PhysicsContact marker;
                marker.normal = float4(0, 1, 0, 0);
                marker.anchorA = float4(float(weld), 0, 0, 0);
                marker.anchorB = float4(0.0f);
                marker.lambda = float4(0, 0, 0, 1);
                contacts[e * PHYS_CONTACTS] = marker;
            }
            return;
        }
    }
    float closing = (length(a.velocity.xyz) + length(b.velocity.xyz) + length(a.angular.xyz) * a.invInertia.w
                     + length(b.angular.xyz) * b.invInertia.w) * p.grid.w;
    PhysicsShapes w = {shapes, samples, sdf};
    PhysManifold m = physCollide(w, a, b, p.grid.y + closing, lane, lanes);
    if (lane != 0) return;
    PhysPose pa = physPose(a), pb = physPose(b);
    pairs[e].contacts = m.count;
    for (uint c = 0; c < m.count; ++c) {
        PhysicsContact out;
        out.normal = float4(m.p[c].n, m.p[c].separation);
        out.anchorA = float4(pa.toBody(m.p[c].pa), m.p[c].ra);
        out.anchorB = float4(pb.toBody(m.p[c].pb), m.p[c].rb);
        out.lambda = float4(0.0f);
        contacts[e * PHYS_CONTACTS + c] = out;
    }
}

kernel void physicsNarrowKernel(constant PhysicsParams&    p        [[buffer(0)]],
                                device const PhysicsBody*  bodies   [[buffer(1)]],
                                device const PhysicsBody*  statics  [[buffer(2)]],
                                device const PhysicsShape* shapes   [[buffer(3)]],
                                device const float4*       samples  [[buffer(4)]],
                                device const SDFScene&     sdf      [[buffer(5)]],
                                device PhysicsPair*        pairs    [[buffer(6)]],
                                device const uint*         counts   [[buffer(7)]],
                                device PhysicsContact*     contacts [[buffer(8)]],
                                constant PhysicsGroup&     group    [[buffer(9)]],
                                device const uint*         weldStarts [[buffer(10)]],   // per body, into weldList
                                device const uint2*        weldList [[buffer(11)]],     // (partner, weld), by partner
                                device const PhysicsFractureWeld* welds [[buffer(12)]],
                                uint t [[thread_position_in_grid]],
                                ushort lane [[thread_index_in_simdgroup]],
                                ushort lanes [[threads_per_simdgroup]])
{
    physNarrowEntry(p, bodies, statics, shapes, samples, sdf, pairs, counts, contacts, group, weldStarts, weldList, welds, t, lane, lanes);
}

// The pairs the colours solve, the extra colours' and the leftovers (their list after the bodies' in `won`): how many,
// and the j-th (j < physSolvedCount): the colours' runs in `order` end where the extra colours' start.
inline uint physSolvedCount(device const uint* colouring) {
    return colouring[2 * PHYS_COLOURS + 3] + colouring[PHYS_COLOURS + 2];
}
inline uint physSolved(device const uint* colouring, device const uint* order, device const uint* won, uint bodies, uint j) {
    uint coloured = colouring[2 * PHYS_COLOURS + 3];
    return j < coloured ? order[j] : won[bodies + j - coloured];
}

// What the fractured objects' narrow phase goes over (PhysicsGPU.encodeNarrow): every entry (as the plain one), the
// owned entries listed after the broad phase (physicsNarrowListKernel: a step's first, not 16 a body), or the pairs
// the colours solve (the refreshes', with the colouring across the GPU: the only ones a refresh looks at).
constant uint PHYS_NARROW_ALL = 0, PHYS_NARROW_LISTED = 1, PHYS_NARROW_SOLVED = 2;

// Body i's owned entries (their link is themselves) into the list after its count (list[0], cleared with the grid).
kernel void physicsNarrowListKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                    device const PhysicsPair* pairs  [[buffer(2)]],
                                    device const uint*        counts [[buffer(3)]],
                                    device atomic_uint*       list   [[buffer(5)]],
                                    uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    uint owned = 0;
    for (uint n = 0; n < counts[i]; ++n) owned += pairs[i * PHYS_PAIRS + n].link == i * PHYS_PAIRS + n ? 1u : 0u;
    if (owned == 0) return;
    uint at = 1 + atomic_fetch_add_explicit(&list[0], owned, memory_order_relaxed);
    device uint* out = (device uint*)list;
    for (uint n = 0; n < counts[i]; ++n) {
        uint e = i * PHYS_PAIRS + n;
        if (pairs[e].link == e) out[at++] = e;
    }
}

// The narrow phase's dispatch over the list (`which` PHYS_NARROW_LISTED) or the solved pairs (PHYS_NARROW_SOLVED),
// `perGroup` entries a threadgroup, into args[0..2] or args[3..5].
kernel void physicsNarrowArgsKernel(device const uint* list      [[buffer(1)]],
                                    device const uint* colouring [[buffer(2)]],
                                    device uint*       args      [[buffer(3)]],
                                    constant uint2&    which     [[buffer(4)]],   // x: which, y: perGroup
                                    uint t [[thread_position_in_grid]])
{
    if (t != 0) return;
    uint n = which.x == PHYS_NARROW_LISTED ? list[0] : physSolvedCount(colouring), at = which.x == PHYS_NARROW_LISTED ? 0 : 3;
    args[at] = (n + which.y - 1) / which.y;
    args[at + 1] = 1;
    args[at + 2] = 1;
}

// ...with fractured objects: at a step's start, a pair neither of whose bodies moves (one woken or held moves), not a
// weld, has no contacts found (PhysicsCPU.idle: no colour, no solve; a sleeping heap's pairs were most of the step).
kernel void physicsFractureNarrowKernel(constant PhysicsParams&    p        [[buffer(0)]],
                                device const PhysicsBody*  bodies   [[buffer(1)]],
                                device const PhysicsBody*  statics  [[buffer(2)]],
                                device const PhysicsShape* shapes   [[buffer(3)]],
                                device const float4*       samples  [[buffer(4)]],
                                device const SDFScene&     sdf      [[buffer(5)]],
                                device PhysicsPair*        pairs    [[buffer(6)]],
                                device const uint*         counts   [[buffer(7)]],
                                device PhysicsContact*     contacts [[buffer(8)]],
                                constant PhysicsGroup&     group    [[buffer(9)]],
                                device const uint*         weldStarts [[buffer(10)]],   // per body, into weldList
                                device const uint2*        weldList [[buffer(11)]],     // (partner, weld), by partner
                                device const PhysicsFractureWeld* welds [[buffer(12)]],
                                device const uint*         wake     [[buffer(13)]],
                                constant PhysicsGrab&      grab     [[buffer(14)]],
                                device const uint*         list     [[buffer(15)]],   // PHYS_NARROW_LISTED: how many, the entries
                                device const uint*         colouring [[buffer(16)]],  // PHYS_NARROW_SOLVED: the colours' pairs
                                device const uint*         order    [[buffer(17)]],
                                device const uint*         won      [[buffer(18)]],
                                constant uint&             which    [[buffer(19)]],
                                uint t [[thread_position_in_grid]],
                                ushort lane [[thread_index_in_simdgroup]],
                                ushort lanes [[threads_per_simdgroup]])
{
    uint e = t / lanes;
    if (which == PHYS_NARROW_LISTED) {
        if (e >= list[0]) return;
        e = list[1 + e];
        t = e * lanes + lane;
    } else if (which == PHYS_NARROW_SOLVED) {
        if (e >= physSolvedCount(colouring)) return;
        e = physSolved(colouring, order, won, p.counts.x, e);
        t = e * lanes + lane;
    }
    uint i = e / PHYS_PAIRS, n = e % PHYS_PAIRS;
    if (i >= p.counts.x || n >= counts[i] || pairs[e].link != e) return;
    uint code = pairs[e].partner, held = grab.target.w > 0.0f ? grab.body : PHYS_NONE;
    bool still = group.first == 0 && !physMoves(bodies[i]) && wake[i] == 0 && i != held
                 && ((code & PHYS_STATIC) != 0 || (!physMoves(bodies[code]) && wake[code] == 0 && code != held));
    if (still) {
        bool welded = false;
        if ((code & PHYS_STATIC) == 0 && (bodies[i].info.y & bodies[code].info.y & PHYS_PIECE) != 0) {
            for (uint k = weldStarts[i], end = weldStarts[i + 1]; k < end; ++k) {
                if (weldList[k].x != code) continue;
                welded = welds[weldList[k].y].info.z == 0;
                break;
            }
        }
        if (!welded) {
            if (lane == 0) pairs[e].contacts = 0;
            return;
        }
    }
    physNarrowEntry(p, bodies, statics, shapes, samples, sdf, pairs, counts, contacts, group, weldStarts, weldList, welds, t, lane, lanes);
}

// MARK: - Substeps

// A sleeping body woken this step wakes (first substep), then a moving body goes by its velocity and gravity.
// (The held body, `held`, is woken and slowed too: PhysicsCPU.integrate.)
// PhysicsWorld.kinematicPose: kinematic body b's pose `alpha` of the way through step `clock`, from its table.
inline PhysPose physKinematicPose(device const float4* flesh, PhysicsFleshHeader hd, PhysicsBody b, uint clock, float alpha) {
    uint column = b.info.y >> 8, rows = hd.counts.y, columns = hd.counts.x;
    uint a = hd.at.x + ((clock % rows) * columns + column) * 2, e = hd.at.x + (((clock + 1) % rows) * columns + column) * 2;
    return physBetween(flesh[a].xyz, flesh[a + 1], flesh[e].xyz, flesh[e + 1], alpha);
}

// PhysicsWorld.moveKinematic.
inline void physMoveKinematic(thread PhysicsBody& b, PhysPose pose, float h) {
    b.prevPosition = float4(b.position.xyz, b.prevPosition.w);
    b.prevRotation = b.rotation;
    b.position = float4(pose.position, b.position.w);
    b.rotation = pose.rotation;
    b.velocity = float4((pose.position - b.prevPosition.xyz) / h, b.velocity.w);
    float4 dq = quatMul(b.rotation, physConj(b.prevRotation));
    if (dq.w < 0.0f) dq = -dq;
    b.angular = float4(2.0f * dq.xyz / h, b.angular.w);
}

inline void physIntegrate(constant PhysicsParams& p, device PhysicsBody* bodies, device uint* wake, uint i, bool held,
                          device const float4* flesh, PhysicsFleshHeader hd, uint clock, float alpha) {
    PhysicsBody b = bodies[i];
    if ((b.info.y & PHYS_KINEMATIC) != 0) {   // to where its table puts it (PhysicsCPU.integrate)
        if (hd.counts.y == 0) return;
        physMoveKinematic(b, physKinematicPose(flesh, hd, b, clock, alpha), p.gravity.w);
        bodies[i] = b;
        return;
    }
    if (wake[i] != 0 || held) {
        b.info.y &= ~PHYS_ASLEEP;
        b.prevPosition.w = 0.0f;
        wake[i] = 0;
    }
    if (physMoves(b)) {
        float h = p.gravity.w;
        b.prevPosition = float4(b.position.xyz, b.prevPosition.w);
        b.prevRotation = b.rotation;
        float decay = held ? max(1.0f - PHYS_HOLD_DAMPING * h, 0.0f) : 1.0f;
        b.angular = float4(b.angular.xyz * decay, b.angular.w);
        float3 v = b.velocity.xyz * decay + p.gravity.xyz * h;
        float speed = length(v);
        if (speed > p.grid.z) v *= p.grid.z / speed;
        b.velocity = float4(v, b.velocity.w);
        b.position = float4(b.position.xyz + v * h, b.position.w);
        b.rotation = physTurn(b.rotation, b.angular.xyz * h);
    }
    bodies[i] = b;
}

struct PhysPoints { float3 pa, pb, ra, rb; };

inline PhysPoints physPoints(PhysicsContact c, PhysicsBody a, PhysicsBody b, bool previous) {
    float3 n = c.normal.xyz;
    bool am = previous && (physMoves(a) || (a.info.y & PHYS_KINEMATIC) != 0), bm = previous && (physMoves(b) || (b.info.y & PHYS_KINEMATIC) != 0);
    float3 xa = am ? a.prevPosition.xyz : a.position.xyz, xb = bm ? b.prevPosition.xyz : b.position.xyz;
    PhysPoints out;
    out.ra = quatRotate(am ? a.prevRotation : a.rotation, c.anchorA.xyz) - n * c.anchorA.w;
    out.rb = quatRotate(bm ? b.prevRotation : b.rotation, c.anchorB.xyz) + n * c.anchorB.w;
    out.pa = xa + out.ra;
    out.pb = xb + out.rb;
    return out;
}

inline float physWeight(PhysicsBody b, float3 r, float3 n) {
    if (!physMoves(b)) return 0.0f;
    float3 rn = cross(r, n);
    return b.position.w + dot(rn, physInvInertia(b.rotation, b.invInertia.xyz, rn));
}

struct PhysPush { float3 impulse; float lambda, speed; float3 ra, rb; };

// PhysicsCPU.contactPush.
inline PhysPush physContactPush(PhysicsContact c, PhysicsBody a, PhysicsBody b, float h) {
    float3 n = c.normal.xyz;
    PhysPoints q = physPoints(c, a, b, false);
    float3 va = a.velocity.xyz + cross(a.angular.xyz, q.ra), vb = b.velocity.xyz + cross(b.angular.xyz, q.rb);
    PhysPush out = {float3(0.0f), 0.0f, dot(va - vb, n), q.ra, q.rb};
    float depth = max(dot(q.pa - q.pb, n), -PHYS_PUSH_SPEED * h);
    if (!(depth < 0.0f)) return out;
    float w = physWeight(a, q.ra, n) + physWeight(b, q.rb, n);
    if (!(w > 0.0f)) return out;
    float lambda = -depth / w;
    float3 impulse = n * lambda;
    PhysPoints o = physPoints(c, a, b, true);
    float3 slide = (q.pa - o.pa) - (q.pb - o.pb);
    float3 tangent = slide - n * dot(slide, n);
    float l = length(tangent);
    if (l > 1e-7f) {
        float3 t = tangent / l;
        float wt = physWeight(a, q.ra, t) + physWeight(b, q.rb, t);
        float friction = sqrt(a.velocity.w * b.velocity.w);
        if (wt > 0.0f && l / wt < friction * lambda) impulse -= t * (l / wt);
    }
    out.impulse = impulse;
    out.lambda = lambda;
    return out;
}

// PhysicsCPU.shove: body b (if it moves) by impulse at lever arm r.
inline void physShove(thread PhysicsBody& b, float3 impulse, float3 r) {
    if (!physMoves(b)) return;
    b.position = float4(b.position.xyz + impulse * b.position.w, b.position.w);
    b.rotation = physTurn(b.rotation, physInvInertia(b.rotation, b.invInertia.xyz, cross(r, impulse)));
}

// PhysicsCPU.kick: body b's velocities (if it moves) by impulse at lever arm r and angular impulse twist.
inline void physKick(thread PhysicsBody& b, float3 impulse, float3 r, float3 twist) {
    if (!physMoves(b)) return;
    b.velocity = float4(b.velocity.xyz + impulse * b.position.w, b.velocity.w);
    b.angular = float4(b.angular.xyz + physInvInertia(b.rotation, b.invInertia.xyz, cross(r, impulse) + twist), b.angular.w);
}

inline void physSolveWeld(device PhysicsFractureWeld& w, thread PhysicsBody& a, thread PhysicsBody& b, bool ownerIsA, float h, float substeps,
                          PhysicsLoose loose, bool struck);
inline bool physStruck(PhysicsFractureState s);
inline bool physLinked(device const PhysicsTables& t, uint i, PhysicsBody a, uint code, PhysicsBody b);

// PhysicsWorld.strike: an impact's impulse onto a piece's strain.
inline void physStrike(device PhysicsFractureState& s, float3 point, float3 push, float impulse) {
    s.strain.x += impulse;
    s.impact += float4(point * impulse, impulse);
    s.direction.xyz += push * impulse;
}

// PhysicsWorld.fixed: a piece held where it is (by the ground, or for now after its parent broke).
inline bool physFixed(PhysicsBody b) { return (b.info.y & PHYS_PIECE) != 0 && b.position.w == 0.0f; }

// PhysicsWorld.hitHeld: a projectile's hardest hit on a held piece this step (PhysicsWorld.hit).
inline void physHitHeld(device const PhysicsTables& t, uint i, PhysicsBody a, uint j, PhysicsBody b, float impulse) {
    if (physFixed(b) && (a.info.y & PHYS_PIECE) == 0 && impulse > t.fracture[i].strain.x) {
        t.fracture[i].strain.x = impulse;
        t.fracture[i].strain.z = float(j);
    }
    if (physFixed(a) && (b.info.y & PHYS_PIECE) == 0 && impulse > t.fracture[j].strain.x) {
        t.fracture[j].strain.x = impulse;
        t.fracture[j].strain.z = float(i);
    }
}

// PhysicsCPU.solvePositions for pair e: its contacts one after the other, each pushing both bodies.
inline void physPushPair(constant PhysicsParams& p, device PhysicsBody* bodies, device const PhysicsBody* statics,
                         device const PhysicsPair* pairs, device PhysicsContact* contacts, uint e) {
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    PhysicsBody a = bodies[i], b = physPartner(code, bodies, statics);
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        uint ci = e * PHYS_CONTACTS + c;
        PhysPush push = physContactPush(contacts[ci], a, b, p.gravity.w);
        contacts[ci].lambda = float4(push.lambda, push.speed, 0.0f, 0.0f);
        if (!(push.lambda > 0.0f)) continue;
        physShove(a, push.impulse, push.ra);
        physShove(b, -push.impulse, push.rb);
    }
    bodies[i] = a;
    if ((code & PHYS_STATIC) == 0) bodies[code] = b;
}

// ...with fractured objects (PhysicsWorld.pushFracturePair): an impact's impulse onto both pieces' strain too, or the
// pair's weld. (Its own function: the plain one stays as it was, so scenes without fractures step as they did.)
inline void physPushFracturePair(constant PhysicsParams& p, device PhysicsBody* bodies, device const PhysicsBody* statics,
                                 device const PhysicsPair* pairs, device PhysicsContact* contacts, uint e, device const PhysicsTables& t) {
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    bool dynamic = (code & PHYS_STATIC) == 0;
    PhysicsBody a = bodies[i], b = physPartner(code, bodies, statics);
    float h = p.gravity.w, g = length(p.gravity.xyz);
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        uint ci = e * PHYS_CONTACTS + c;
        PhysicsContact contact = contacts[ci];
        if (contact.lambda.w == 1.0f) {   // a weld
            uint w = uint(contact.anchorA.x);
            // (Torn by an impact, it breaks: either piece struck this step, or taking over its parent's break.)
            bool struck = physStruck(t.fracture[i]) || physStruck(t.fracture[code]);
            physSolveWeld(t.welds[w], a, b, t.welds[w].info.x == i, h, p.softDamping.z, t.loose, struck);
            if (t.welds[w].info.z == 2) t.links[PHYS_LINK_NEW] = 1;   // (the next gather has links to find)
            continue;
        }
        PhysPush push = physContactPush(contact, a, b, h);
        contacts[ci].lambda = float4(push.lambda, push.speed, 0.0f, 0.0f);
        if (!(push.lambda > 0.0f)) continue;
        if (((a.info.y | b.info.y) & PHYS_PIECE) != 0 && -push.speed > PHYS_IMPACT_SPEED   // an impact, not a rest
            && !physLinked(t, i, a, code, b)) {
            float impulse = push.lambda / h;
            float3 point = physPoints(contact, a, b, false).pa, n = contact.normal.xyz;
            if ((a.info.y & PHYS_PIECE) != 0) physStrike(t.fracture[i], point, n, impulse);
            if (dynamic && (b.info.y & PHYS_PIECE) != 0) physStrike(t.fracture[code], point, -n, impulse);
            if (dynamic) physHitHeld(t, i, a, code, b, impulse);
        }
        physShove(a, push.impulse, push.ra);
        physShove(b, -push.impulse, push.rb);
    }
    bodies[i] = a;
    if (dynamic) bodies[code] = b;
}

// PhysicsCPU.hold: the held body i, right after it is integrated (by its thread).
inline void physHold(device PhysicsBody* bodies, constant PhysicsGrab& g, uint i) {
    PhysicsBody b = bodies[i];
    if (!physMoves(b)) return;
    float3 r = quatRotate(b.rotation, g.anchor.xyz);
    float3 gap = g.target.xyz - (b.position.xyz + r);
    float l = length(gap);
    if (!(l > 1e-7f)) return;
    float3 n = gap / l;
    float w = physWeight(b, r, n);
    if (!(w > 0.0f)) return;
    physShove(b, n * (l * PHYS_HOLD_PULL / w), r);
    bodies[i] = b;
}

// The end of PhysicsCPU.solvePositions for body b: its velocities from how far the substep took it.
inline PhysicsBody physTaken(PhysicsBody b, float h) {
    if (!physMoves(b)) return b;
    b.velocity = float4((b.position.xyz - b.prevPosition.xyz) / h, b.velocity.w);
    float4 dq = quatMul(b.rotation, physConj(b.prevRotation));
    if (dq.w < 0.0f) dq = -dq;
    b.angular = float4(2.0f * dq.xyz / h, b.angular.w);
    return b;
}

// The turn (its axis by its angle, small) from rotation q0 to q1, as physTurn takes it.
inline float3 physTurned(float4 q0, float4 q1) {
    float4 dq = quatMul(q1, physConj(q0));
    if (dq.w < 0.0f) dq = -dq;
    return 2.0f * dq.xyz;
}

inline void physTakeVelocities(constant PhysicsParams& p, device PhysicsBody* bodies, uint i) {
    PhysicsBody b = bodies[i];
    if (!physMoves(b)) return;
    bodies[i] = physTaken(b, p.gravity.w);
}

// PhysicsCPU.turnWeight.
inline float physTurnWeight(PhysicsBody b, float3 k) {
    return physMoves(b) ? dot(k, physInvInertia(b.rotation, b.invInertia.xyz, k)) : 0.0f;
}

struct PhysKick { bool valid; float3 impulse, twist, ra, rb; };

// PhysicsCPU.contactKick.
inline PhysKick physContactKick(PhysicsContact c, PhysicsBody a, PhysicsBody b, constant PhysicsParams& p) {
    PhysKick out = {false, float3(0.0f), float3(0.0f), float3(0.0f), float3(0.0f)};
    float lambda = c.lambda.x;
    if (!(lambda > 0.0f)) return out;
    float3 n = c.normal.xyz;
    float h = p.gravity.w;
    PhysPoints q = physPoints(c, a, b, false);
    float3 va = a.velocity.xyz + cross(a.angular.xyz, q.ra), vb = b.velocity.xyz + cross(b.angular.xyz, q.rb);
    float3 v = va - vb;
    float vn = dot(v, n);
    float3 vt = v - n * vn;
    float3 dv = float3(0.0f);
    float slide = length(vt);
    if (slide > 1e-6f) {
        float friction = sqrt(a.velocity.w * b.velocity.w);
        float pushed = lambda * (physWeight(a, q.ra, n) + physWeight(b, q.rb, n)) / h;
        dv -= vt / slide * min(friction * pushed, slide);
    }
    float before = c.lambda.y;
    float e = abs(before) <= 2.0f * length(p.gravity.xyz) * h ? 0.0f : max(a.angular.w, b.angular.w);
    dv += n * (-vn + max(-e * before, 0.0f));
    float l = length(dv);
    if (l > 1e-7f) {
        float w = physWeight(a, q.ra, dv / l) + physWeight(b, q.rb, dv / l);
        if (w > 0.0f) out.impulse = dv / w;
    }
    float3 spin = a.angular.xyz - b.angular.xyz, about = n * dot(spin, n);
    for (uint k = 0; k < 2; ++k) {
        float3 part = k == 0 ? spin - about : about;
        float resistance = k == 0 ? p.rolling.x : p.rolling.y;
        float speed = length(part);
        if (!(speed > 1e-6f)) continue;
        float3 axis = part / speed;
        float w = physTurnWeight(a, axis) + physTurnWeight(b, axis);
        if (!(w > 0.0f)) continue;
        out.twist -= axis * min(speed / w, resistance * lambda / h);
    }
    out.valid = any(out.impulse != 0.0f) || any(out.twist != 0.0f);
    out.ra = q.ra;
    out.rb = q.rb;
    return out;
}

// PhysicsCPU.solveVelocities for pair e.
inline void physKickPair(constant PhysicsParams& p, device PhysicsBody* bodies, device const PhysicsBody* statics,
                         device const PhysicsPair* pairs, device const PhysicsContact* contacts, uint e) {
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    PhysicsBody a = bodies[i], b = physPartner(code, bodies, statics);
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        PhysKick kick = physContactKick(contacts[e * PHYS_CONTACTS + c], a, b, p);
        if (!kick.valid) continue;
        physKick(a, kick.impulse, kick.ra, kick.twist);
        physKick(b, -kick.impulse, kick.rb, -kick.twist);
    }
    bodies[i] = a;
    if ((code & PHYS_STATIC) == 0) bodies[code] = b;
}

// PhysicsWorld.kickFracturePair: the kicks, an impact's normal impulse onto both pieces' strain too.
inline void physKickFracturePair(constant PhysicsParams& p, device PhysicsBody* bodies, device const PhysicsBody* statics,
                                 device const PhysicsPair* pairs, device const PhysicsContact* contacts, uint e,
                                 device const PhysicsTables& t) {
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    bool dynamic = (code & PHYS_STATIC) == 0;
    PhysicsBody a = bodies[i], b = physPartner(code, bodies, statics);
    float g = length(p.gravity.xyz), h = p.gravity.w;
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        PhysicsContact contact = contacts[e * PHYS_CONTACTS + c];
        PhysKick kick = physContactKick(contact, a, b, p);
        if (!kick.valid) continue;
        if (contact.lambda.y < -PHYS_IMPACT_SPEED && ((a.info.y | b.info.y) & PHYS_PIECE) != 0 && !physLinked(t, i, a, code, b)) {
            float3 n = contact.normal.xyz;
            float impulse = max(dot(kick.impulse, n), 0.0f);
            if (impulse > 0.0f) {
                float3 point = physPoints(contact, a, b, false).pa;
                if ((a.info.y & PHYS_PIECE) != 0) physStrike(t.fracture[i], point, n, impulse);
                if (dynamic && (b.info.y & PHYS_PIECE) != 0) physStrike(t.fracture[code], point, -n, impulse);
                if (dynamic) physHitHeld(t, i, a, code, b, impulse);
            }
        }
        physKick(a, kick.impulse, kick.ra, kick.twist);
        physKick(b, -kick.impulse, kick.rb, -kick.twist);
    }
    bodies[i] = a;
    if (dynamic) bodies[code] = b;
}

// MARK: - Joints

// PhysicsCPU.swivel.
inline void physSwivel(thread PhysicsBody& a, thread PhysicsBody& b, float3 correction) {
    float angle = length(correction);
    if (!(angle > 1e-7f)) return;
    float3 k = correction / angle;
    float w = physTurnWeight(a, k) + physTurnWeight(b, k);
    if (!(w > 0.0f)) return;
    float3 impulse = k * (angle / w);
    if (physMoves(a)) a.rotation = physTurn(a.rotation, physInvInertia(a.rotation, a.invInertia.xyz, impulse));
    if (physMoves(b)) b.rotation = physTurn(b.rotation, -physInvInertia(b.rotation, b.invInertia.xyz, impulse));
}

// PhysicsCPU.limitAngle.
inline float3 physLimitAngle(float3 n, float3 n1, float3 n2, float lo, float hi) {
    float phi = atan2(dot(cross(n1, n2), n), dot(n1, n2));
    return n * (phi - min(max(phi, lo), hi));
}

// PhysicsCPU.across.
inline float3 physAcross(float3 v, float3 n) {
    float3 u = v - n * dot(v, n);
    float l = length(u);
    return l > 1e-6f ? u / l : float3(0.0f);
}

// PhysicsCPU.solveJoint, by the thread that has joint k (no other of its colour shares a body).
inline void physSolveJoint(device PhysicsBody* bodies, PhysicsJoint j) {
    PhysicsBody a = bodies[j.info.x], b = bodies[j.info.y];
    if (!physMoves(a) && !physMoves(b)) return;
    float lo = j.axisA.w, hi = j.axisB.w;
    float3 axisA = quatRotate(a.rotation, j.axisA.xyz), axisB = quatRotate(b.rotation, j.axisB.xyz);
    float3 bend = cross(axisA, axisB);
    float sine = length(bend);
    if (j.info.z == PHYS_HINGE) {
        if (sine > 1e-6f) physSwivel(a, b, bend / sine * atan2(sine, dot(axisA, axisB)));
        axisA = quatRotate(a.rotation, j.axisA.xyz);
        float3 n1 = physAcross(quatRotate(a.rotation, j.referenceA.xyz), axisA);
        float3 n2 = physAcross(quatRotate(b.rotation, j.referenceB.xyz), axisA);
        physSwivel(a, b, physLimitAngle(axisA, n1, n2, lo, hi));
    } else {
        float swing = atan2(sine, dot(axisA, axisB));
        if (sine > 1e-6f && swing > j.referenceA.w) physSwivel(a, b, bend / sine * (swing - j.referenceA.w));
        axisA = quatRotate(a.rotation, j.axisA.xyz);
        axisB = quatRotate(b.rotation, j.axisB.xyz);
        float3 mid = axisA + axisB;
        float l = length(mid);
        if (l > 1e-6f) {
            float3 n = mid / l;
            float3 n1 = physAcross(quatRotate(a.rotation, j.referenceA.xyz), n);
            float3 n2 = physAcross(quatRotate(b.rotation, j.referenceB.xyz), n);
            physSwivel(a, b, physLimitAngle(n, n1, n2, lo, hi));
        }
    }
    float3 ra = quatRotate(a.rotation, j.anchorA.xyz), rb = quatRotate(b.rotation, j.anchorB.xyz);
    float3 gap = (b.position.xyz + rb) - (a.position.xyz + ra);
    float l = length(gap);
    if (l > 1e-7f) {
        float3 n = gap / l;
        float w = physWeight(a, ra, n) + physWeight(b, rb, n);
        if (w > 0.0f) {
            physShove(a, n * (l / w), ra);
            physShove(b, -n * (l / w), rb);
        }
    }
    bodies[j.info.x] = a;
    bodies[j.info.y] = b;
}

// PhysicsCPU.anchorTurnWeight.
inline float physAnchorTurnWeight(PhysicsBody b, float3 k, float3 r) {
    float w = physTurnWeight(b, k);
    if (!(w > 0.0f)) return 0.0f;
    return 1.0f / (1.0f / w + length_squared(cross(k, r)) / b.position.w);
}

// PhysicsCPU.dampJoint.
inline void physDampJoint(device PhysicsBody* bodies, PhysicsJoint j, float h) {
    PhysicsBody a = bodies[j.info.x], b = bodies[j.info.y];
    float3 relative = b.angular.xyz - a.angular.xyz;
    float speed = length(relative);
    if (!(speed > 1e-6f)) return;
    float3 k = relative / speed;
    float3 ra = quatRotate(a.rotation, j.anchorA.xyz), rb = quatRotate(b.rotation, j.anchorB.xyz);
    float wa = physAnchorTurnWeight(a, k, ra), wb = physAnchorTurnWeight(b, k, rb);
    if (!(wa + wb > 0.0f)) return;
    float impulse = speed * min(j.referenceB.w * h, 1.0f) / (wa + wb);
    if (wa > 0.0f) {
        float3 turn = k * (impulse * wa);
        a.angular = float4(a.angular.xyz + turn, a.angular.w);
        a.velocity = float4(a.velocity.xyz - cross(turn, ra), a.velocity.w);
    }
    if (wb > 0.0f) {
        float3 turn = -k * (impulse * wb);
        b.angular = float4(b.angular.xyz + turn, b.angular.w);
        b.velocity = float4(b.velocity.xyz - cross(turn, rb), b.velocity.w);
    }
    bodies[j.info.x] = a;
    bodies[j.info.y] = b;
}

// MARK: - Welds (Physics+Fracture.swift)

// PhysicsWorld.lifetime: how long the link weld w becomes lasts (s), by a hash of its pieces.
inline float physLifetime(PhysicsFractureWeld w, PhysicsLoose loose) {
    uint x = (w.info.x * 0x9E3779B1u) ^ (w.info.y * 0x85EBCA77u);
    x ^= x >> 15;
    x *= 0x2C1B3C6Du;
    x ^= x >> 12;
    float u = float(x & 0xFFFFu) / 65535.0f;
    return loose.time.z * (1.0f + loose.time.w * (2.0f * u - 1.0f));
}

// PhysicsWorld.goesLoose: a weld giving way with its anchors `gap` and its turn `angle` from rest goes loose.
inline bool physGoesLoose(PhysicsLoose loose, float gap, float angle) {
    return loose.flags.x != 0.0f && gap < loose.play.x + loose.play.y && angle < loose.play.z;
}

// PhysicsWorld.weld: y's turn back to x's times the rest, then their anchors together; broken instead when the force
// and moment that takes pass what it holds (or loose, if it gave way under a load and not an impact).
inline void physWeld(device PhysicsFractureWeld& w, thread PhysicsBody& x, thread PhysicsBody& y, float h, float substeps,
                     PhysicsLoose loose, bool struck) {
    float4 target = quatMul(x.rotation, w.rest);
    float4 dq = quatMul(y.rotation, physConj(target));
    if (dq.w < 0.0f) dq = -dq;
    float3 theta = 2.0f * dq.xyz;
    float angle = length(theta);
    float moment = 0.0f;
    if (angle > 1e-7f) {
        float3 k = theta / angle;
        float wa = physTurnWeight(x, k) + physTurnWeight(y, k);
        if (wa > 0.0f) moment = angle / wa / (h * h);
    }
    float3 ra = quatRotate(x.rotation, w.anchorA.xyz), rb = quatRotate(y.rotation, w.anchorB.xyz);
    float3 gap = (y.position.xyz + rb) - (x.position.xyz + ra);
    float l = length(gap);
    float force = 0.0f;
    if (l > 1e-7f) {
        float3 n = gap / l;
        float wl = physWeight(x, ra, n) + physWeight(y, rb, n);
        if (wl > 0.0f) force = l / wl / (h * h);
    }
    float load = force / w.anchorA.w + moment / (w.anchorA.w * max(w.anchorB.w, 1e-3f));
    float k = 1.0f / substeps, average = as_type<float>(w.info.w) * (1.0f - k) + load * k;
    w.info.w = as_type<uint>(average);
    if (average > 1.0f || l > PHYS_WELD_GAP || angle > PHYS_WELD_TWIST) {
        if (!struck && physGoesLoose(loose, l, angle)) {
            w.info.z = 2;
            w.info.w = 0;
            w.loose = float4(0.0f, physLifetime(w, loose), 0.0f, w.loose.w);
        } else {
            w.info.z = 1;
        }
        return;
    }
    if (angle > 1e-7f) physSwivel(x, y, theta);
    ra = quatRotate(x.rotation, w.anchorA.xyz);
    rb = quatRotate(y.rotation, w.anchorB.xyz);
    gap = (y.position.xyz + rb) - (x.position.xyz + ra);
    l = length(gap);
    if (!(l > 1e-7f)) return;
    float3 n = gap / l;
    float wl = physWeight(x, ra, n) + physWeight(y, rb, n);
    if (!(wl > 0.0f)) return;
    physShove(x, n * (l / wl), ra);
    physShove(y, -n * (l / wl), rb);
}

// PhysicsWorld.solveWeld: a is the pair's owner, b its partner; the weld's A is a if ownerIsA.
inline void physSolveWeld(device PhysicsFractureWeld& w, thread PhysicsBody& a, thread PhysicsBody& b, bool ownerIsA, float h, float substeps,
                          PhysicsLoose loose, bool struck) {
    if (w.info.z != 0 || (!physMoves(a) && !physMoves(b))) return;
    if (ownerIsA) physWeld(w, a, b, h, substeps, loose, struck); else physWeld(w, b, a, h, substeps, loose, struck);
}

// MARK: - Loose joints (Physics+LooseJoints.swift)

// PhysicsWorld.struck: a piece took an impact this step or lately (or its parent's break).
inline bool physStruck(PhysicsFractureState s) { return s.strain.x + s.strain.z > 0.0f || s.hold.y > 0.0f; }

// PhysicsWorld.linked: body i (a) and partner `code` (b) are linked by a loose weld (their contacts are its hinge).
inline bool physLinked(device const PhysicsTables& t, uint i, PhysicsBody a, uint code, PhysicsBody b) {
    if (t.loose.flags.x == 0.0f || (code & PHYS_STATIC) != 0 || (a.info.y & b.info.y & PHYS_PIECE) == 0) return false;
    for (uint k = t.weldStarts[i], end = t.weldStarts[i + 1]; k < end; ++k) {
        if (t.weldList[k].x == code) return t.welds[t.weldList[k].y].info.z == 2;
    }
    return false;
}

// PhysicsWorld.looseLink: loose weld w between its A (x) and B (y), one of which moves: the turn back within the bend,
// then the anchors within the play (each a spring of the compliance its strength gives; the lighter piece's share
// capped); its load averaged over about a step, and the fatigue it leaves; let go past its strength, reach or fatigue.
inline void physLooseLink(device PhysicsFractureWeld& w, thread PhysicsBody& x, thread PhysicsBody& y, PhysicsLoose loose, float h,
                          float substeps) {
    float bend = loose.play.z;
    float4 target = quatMul(x.rotation, w.rest);
    float4 dq = quatMul(y.rotation, physConj(target));
    if (dq.w < 0.0f) dq = -dq;
    float3 theta = 2.0f * dq.xyz;
    float angle = length(theta);
    float holds = loose.hold.y * w.anchorA.w, lever = max(w.anchorB.w, 1e-3f);
    float moment = 0.0f;
    if (angle > bend) {
        float3 k = theta / angle;
        float over = angle - bend, wa = physTurnWeight(x, k) + physTurnWeight(y, k);
        float alpha = loose.hold.x / (holds * lever) / (h * h);
        if (wa > 0.0f) {
            float lambda = over / (wa + alpha);
            moment = lambda / (h * h);
            physSwivel(x, y, k * (lambda * wa));
        }
    }
    float3 ra = quatRotate(x.rotation, w.anchorA.xyz), rb = quatRotate(y.rotation, w.anchorB.xyz);
    float3 gap = (y.position.xyz + rb) - (x.position.xyz + ra);
    float l = length(gap);
    float play = loose.play.x + 2.0f * w.loose.w * sin(min(angle, bend) / 2.0f);
    float force = 0.0f;
    if (l > play) {
        float3 n = gap / l;
        float wx = physWeight(x, ra, n), wy = physWeight(y, rb, n), ratio = loose.time.y;
        // (The lighter piece moved as if no more than massRatio times lighter.)
        float sx = 1.0f, sy = 1.0f;
        if (wx > 0.0f && wy > 0.0f) {
            if (wx > ratio * wy) sx = ratio * wy / wx; else if (wy > ratio * wx) sy = ratio * wx / wy;
            wx *= sx;
            wy *= sy;
        }
        float alpha = loose.play.w / holds / (h * h);
        if (wx + wy > 0.0f) {
            float lambda = (l - play) / (wx + wy + alpha);
            force = lambda / (h * h);
            physShove(x, n * (lambda * sx), ra);
            physShove(y, -n * (lambda * sy), rb);
        }
    }
    float load = force / holds + moment / (holds * lever);
    float k = 1.0f / substeps, average = as_type<float>(w.info.w) * (1.0f - k) + load * k;
    w.info.w = as_type<uint>(average);
    w.loose.x += max(average - loose.hold.z, 0.0f) * h;
    // (Why it let go: 1 its load, 2 its stretch, 3 its fatigue; 4 its piece came free, 5 its piece broke, 6 its time.)
    float why = average > 1.0f ? 1.0f : l > play + loose.play.y ? 2.0f : w.loose.x > loose.hold.w ? 3.0f : 0.0f;
    if (why > 0.0f) {
        w.info.z = 1;
        w.loose.z = why;
    }
}

// PhysicsWorld.dampLink: loose weld w's pieces' relative turning fades at the link's rate (as physDampJoint).
inline void physDampLink(PhysicsFractureWeld w, thread PhysicsBody& x, thread PhysicsBody& y, PhysicsLoose loose, float h) {
    float3 relative = y.angular.xyz - x.angular.xyz;
    float speed = length(relative);
    if (!(speed > 1e-6f)) return;
    float3 k = relative / speed;
    float3 ra = quatRotate(x.rotation, w.anchorA.xyz), rb = quatRotate(y.rotation, w.anchorB.xyz);
    float wa = physAnchorTurnWeight(x, k, ra), wb = physAnchorTurnWeight(y, k, rb);
    if (!(wa + wb > 0.0f)) return;
    float impulse = speed * min(loose.time.x * h, 1.0f) / (wa + wb);
    if (wa > 0.0f) {
        float3 turn = k * (impulse * wa);
        x.angular = float4(x.angular.xyz + turn, x.angular.w);
        x.velocity = float4(x.velocity.xyz - cross(turn, ra), x.velocity.w);
    }
    if (wb > 0.0f) {
        float3 turn = -k * (impulse * wb);
        y.angular = float4(y.angular.xyz + turn, y.angular.w);
        y.velocity = float4(y.velocity.xyz - cross(turn, rb), y.velocity.w);
    }
}

// Link w's pull (or its damping: `damp`), if it still holds and one of its pieces moves.
inline void physLinkAt(device PhysicsBody* bodies, device const PhysicsTables& t, uint w, float h, float substeps, bool damp) {
    device PhysicsFractureWeld& weld = t.welds[w];
    if (weld.info.z != 2) return;
    uint ia = weld.info.x, ib = weld.info.y;
    PhysicsBody x = bodies[ia], y = bodies[ib];
    if (!physMoves(x) && !physMoves(y)) return;
    if (damp) physDampLink(weld, x, y, t.loose, h); else physLooseLink(weld, x, y, t.loose, h, substeps);
    bodies[ia] = x;
    bodies[ib] = y;
}

// PhysicsWorld.solveLooseLinks (or dampLooseLinks: `damp`), by one threadgroup: a colour's links on every thread (they
// share no piece), a colour after another, then those no colour took on one. Every thread calls it (its barriers).
inline void physSolveLinks(device PhysicsBody* bodies, device const PhysicsTables& t, float h, float substeps, bool damp, uint tid, uint width) {
    device const uint* links = t.links;
    device const uint* order = links + PHYS_LINK_HEAD;
    uint used = links[PHYS_LINK_COLOURS + 2];
    for (uint c = 0; c < used; ++c) {
        for (uint k = links[c] + tid; k < links[c + 1]; k += width) physLinkAt(bodies, t, order[k], h, substeps, damp);
        threadgroup_barrier(mem_flags::mem_device);
    }
    if (links[PHYS_LINK_COLOURS] < links[PHYS_LINK_COLOURS + 1]) {
        if (tid == 0) {
            for (uint k = links[PHYS_LINK_COLOURS]; k < links[PHYS_LINK_COLOURS + 1]; ++k) physLinkAt(bodies, t, order[k], h, substeps, damp);
        }
        threadgroup_barrier(mem_flags::mem_device);
    }
}

// MARK: - Colours

// PhysicsCPU.priority (the high half; the entry is the low).
inline uint physPairPriority(uint e) {
    uint x = e * 0x9E3779B1u;
    x ^= x >> 16;
    x *= 0x85EBCA6Bu;
    x ^= x >> 13;
    return x;
}

// Whether entry e is a pair the substeps solve: an owned one with contacts.
inline bool physLive(device const PhysicsPair* pairs, device const uint* counts, uint e) {
    return e % PHYS_PAIRS < counts[e / PHYS_PAIRS] && pairs[e].link == e && pairs[e].contacts > 0;
}

// Whether uncoloured pair e outranks every other uncoloured pair with contacts body i is in.
inline bool physOutranks(device const PhysicsPair* pairs, device const uint* counts, uint i, uint e) {
    uint mine = physPairPriority(e);
    for (uint n = 0; n < counts[i]; ++n) {
        uint q = pairs[i * PHYS_PAIRS + n].link;
        if (q == PHYS_NONE || q == e || pairs[q].contacts == 0 || pairs[q].pad != PHYS_NONE) continue;
        uint theirs = physPairPriority(q);
        if (theirs > mine || (theirs == mine && q > e)) return false;
    }
    return true;
}

// The colours the pairs with contacts body i is in have.
inline uint physColoursAround(device const PhysicsPair* pairs, device const uint* counts, uint i, uint e) {
    uint used = 0;
    for (uint n = 0; n < counts[i]; ++n) {
        uint q = pairs[i * PHYS_PAIRS + n].link;
        if (q == PHYS_NONE || q == e || pairs[q].contacts == 0 || pairs[q].pad >= PHYS_COLOURS) continue;
        used |= 1u << pairs[q].pad;
    }
    return used;
}

// PhysicsCPU.colourPairs, by the threadgroup, once a step: the pairs by colour onto `order` (in any order within one:
// its pairs share no body), into `colouring` where each colour begins, then the colours and how many pairs the rounds
// left (pad = leftover: one thread takes them in entry order). `live` holds the pairs with contacts, `won` a round's.
// `extra` (with fractured objects, `bodies` of them: PhysicsCPU.colourPairs): then what the rounds leave, the one-sided
// pairs most of all, is coloured by thread 0 in entry order into up to PHYS_COLOURS more colours after the rest (each
// body in each at most once: colouring[PHYS_COLOURS + 3 + c] where colour c starts, then how many there are), and
// only what is left after those is solved one pair after another. A heap of pieces left thousands: one thread took
// 0.4 s a step.
// With fractured objects (PhysicsCPU.idle): pair e neither of whose bodies moves this step (one woken, `wake`, or
// held moves), not a weld: no colour, and the rounds pass it by (pad = PHYS_IDLE).
inline bool physIdle(device const PhysicsPair* pairs, device const PhysicsBody* bodies, device const uint* wake,
                     constant PhysicsGrab& grab, device const PhysicsContact* contacts, uint e) {
    uint i = e / PHYS_PAIRS, code = pairs[e].partner, held = grab.target.w > 0.0f ? grab.body : PHYS_NONE;
    if (physMoves(bodies[i]) || wake[i] != 0 || i == held || contacts[e * PHYS_CONTACTS].lambda.w == 1.0f) return false;
    return (code & PHYS_STATIC) != 0 || !(physMoves(bodies[code]) || wake[code] != 0 || code == held);
}

// PhysicsCPU.colourPairs' extra colours (physColourPairs, and with fractured objects physicsColourExtraKernel): the
// pairs the rounds left, in entry order, into up to PHYS_COLOURS more colours by thread 0; the rest into a list.
inline void physColourExtra(device PhysicsPair* pairs, device const uint* counts, device uint* order, device uint* won,
                            device uint* live, device uint* colouring, uint entries, uint t, uint width, uint bodies,
                            threadgroup uint* scratch) {
    // The left-over pairs in entry order into `live`: each thread a run of bodies, at its place after the runs before.
    uint chunk = (bodies + width - 1) / width, first = min(t * chunk, bodies), end = min(first + chunk, bodies);
    uint mine = 0;
    for (uint i = first; i < end; ++i) {
        won[i] = 0;   // (now each body's extra colours)
        for (uint n = 0; n < counts[i]; ++n) mine += pairs[i * PHYS_PAIRS + n].pad == PHYS_LEFTOVER ? 1u : 0u;
    }
    scratch[t] = mine;
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    uint listed = 0;
    if (t == 0) {
        for (uint k = 0; k < width; ++k) { uint c = scratch[k]; scratch[k] = listed; listed += c; }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint at = scratch[t];
    for (uint i = first; i < end; ++i) {
        for (uint n = 0; n < counts[i]; ++n) if (pairs[i * PHYS_PAIRS + n].pad == PHYS_LEFTOVER) live[at++] = i * PHYS_PAIRS + n;
    }
    threadgroup_barrier(mem_flags::mem_device);
    if (t == 0) {
        uint cursor[PHYS_COLOURS];
        for (uint c = 0; c < PHYS_COLOURS; ++c) cursor[c] = 0;
        uint kept = 0, rest = 0;
        for (uint k = 0; k < listed; ++k) {
            uint e = live[k];
            uint i = e / PHYS_PAIRS, code = pairs[e].partner;
            bool both = (code & PHYS_STATIC) == 0;
            uint used = won[i] | (both ? won[code] : 0u);
            // (Still left over: their list, in entry order, after the bodies' colours; `won` has an entry a pair.)
            if (used == 0xFFFFFFFFu) { if (bodies + rest < entries) won[bodies + rest++] = e; continue; }
            uint c = ctz(~used);
            won[i] |= 1u << c;
            if (both) won[code] |= 1u << c;
            pairs[e].pad = PHYS_COLOURS + c;
            cursor[c] += 1;
            live[kept++] = e;
        }
        uint at = colouring[PHYS_COLOURS], more = 0;
        for (uint c = 0; c < PHYS_COLOURS; ++c) {
            uint k = cursor[c];
            colouring[PHYS_COLOURS + 3 + c] = at;
            cursor[c] = at;
            at += k;
            if (k > 0) more = c + 1;
        }
        colouring[2 * PHYS_COLOURS + 3] = at;
        colouring[2 * PHYS_COLOURS + 4] = more;
        colouring[PHYS_COLOURS + 2] = rest;
        for (uint k = 0; k < kept; ++k) {
            uint e = live[k];
            order[cursor[pairs[e].pad - PHYS_COLOURS]++] = e;
        }
    }
    threadgroup_barrier(mem_flags::mem_device);
}

inline void physColourPairs(device PhysicsPair* pairs, device const uint* counts, device uint* order, device uint* won,
                            device uint* live, device uint* colouring, threadgroup atomic_uint* tally,
                            threadgroup atomic_uint* perColour, uint entries, uint t, uint width, bool extra, uint bodies,
                            threadgroup uint* scratch, device const PhysicsBody* bodyRecords, device const uint* wake,
                            constant PhysicsGrab& grab, device const PhysicsContact* contacts) {
    if (t == 0) atomic_store_explicit(&tally[0], 0u, memory_order_relaxed);
    for (uint c = t; c < PHYS_COLOURS; c += width) atomic_store_explicit(&perColour[c], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint e = t; e < entries; e += width) {
        // (A one-sided pair, PhysicsCPU.link, is left over from the start: it is in only one of its bodies' lists.)
        bool oneSided = pairs[e].pad == PHYS_ONE_SIDED;
        pairs[e].pad = PHYS_NONE;
        if (!physLive(pairs, counts, e)) continue;
        if (extra && physIdle(pairs, bodyRecords, wake, grab, contacts, e)) { pairs[e].pad = PHYS_IDLE; continue; }
        if (oneSided) pairs[e].pad = PHYS_LEFTOVER;
        live[atomic_fetch_add_explicit(&tally[0], 1u, memory_order_relaxed)] = e;
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    uint lives = atomic_load_explicit(&tally[0], memory_order_relaxed);
    for (uint round = 0; round < PHYS_ROUNDS; ++round) {
        if (t == 0) atomic_store_explicit(&tally[1], 0u, memory_order_relaxed);
        for (uint j = t; j < lives; j += width) {
            uint e = live[j], code = pairs[e].partner;
            won[e] = pairs[e].pad == PHYS_NONE && physOutranks(pairs, counts, e / PHYS_PAIRS, e)
                     && ((code & PHYS_STATIC) != 0 || physOutranks(pairs, counts, code, e)) ? 1u : 0u;
        }
        threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
        // A round's winners share no body, nor any pair beside one: each reads colours no other is writing.
        for (uint j = t; j < lives; j += width) {
            uint e = live[j], code = pairs[e].partner;
            if (won[e] != 0) {
                uint used = physColoursAround(pairs, counts, e / PHYS_PAIRS, e);
                if ((code & PHYS_STATIC) == 0) used |= physColoursAround(pairs, counts, code, e);
                pairs[e].pad = ctz(~used);
            } else if (pairs[e].pad == PHYS_NONE) {
                atomic_fetch_add_explicit(&tally[1], 1u, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
        bool done = atomic_load_explicit(&tally[1], memory_order_relaxed) == 0;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (done) break;
    }
    if (t == 0) atomic_store_explicit(&tally[1], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint j = t; j < lives; j += width) {
        uint e = live[j];
        if (pairs[e].pad == PHYS_NONE) {
            pairs[e].pad = PHYS_LEFTOVER;
            atomic_fetch_add_explicit(&tally[1], 1u, memory_order_relaxed);
        } else if (pairs[e].pad == PHYS_LEFTOVER) {   // (one-sided)
            atomic_fetch_add_explicit(&tally[1], 1u, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&perColour[pairs[e].pad], 1u, memory_order_relaxed);
        }
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    if (t == 0) {
        uint at = 0, colours = 0;
        for (uint c = 0; c < PHYS_COLOURS; ++c) {
            colouring[c] = at;
            uint k = atomic_load_explicit(&perColour[c], memory_order_relaxed);
            if (k > 0) colours = c + 1;
            atomic_store_explicit(&perColour[c], at, memory_order_relaxed);
            at += k;
        }
        colouring[PHYS_COLOURS] = at;
        for (uint c = colours; c < PHYS_COLOURS; ++c) colouring[c] = at;
        colouring[PHYS_COLOURS + 1] = colours;
        colouring[PHYS_COLOURS + 2] = atomic_load_explicit(&tally[1], memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    for (uint j = t; j < lives; j += width) {
        uint e = live[j], c = pairs[e].pad;
        if (c < PHYS_COLOURS) order[atomic_fetch_add_explicit(&perColour[c], 1u, memory_order_relaxed)] = e;
    }
    threadgroup_barrier(mem_flags::mem_device);
    if (!extra) return;
    physColourExtra(pairs, counts, order, won, live, colouring, entries, t, width, bodies, scratch);
}

// MARK: The colouring across the GPU (with fractured objects)
//
// physColourPairs' rounds as dispatches over the live pairs, each round's winners from the last's colours (as the
// threadgroup's barriers had them): the same colours, on every core, not one. A heap's 10,000 pairs took a core
// 12 ms. `work` (uints): [0] the live pairs, [1 + r] round r's uncoloured, [PHYS_CW_LEFT] the left over,
// [PHYS_CW_COLOUR + c] colour c's count (then its cursor), [PHYS_CW_ARGS] the live pairs' dispatch (threadgroups).
// (`work` is buffer 4 throughout: buffer 0 holds the step's params for every kernel after.)
constant uint PHYS_CW_LEFT = 1 + PHYS_ROUNDS, PHYS_CW_COLOUR = PHYS_CW_LEFT + 1, PHYS_CW_ARGS = PHYS_CW_COLOUR + PHYS_COLOURS;
constant uint PHYS_CW_WIDTH = 64;   // threads a group over the live pairs

kernel void physicsColourResetKernel(device uint* work [[buffer(4)]], uint t [[thread_position_in_grid]]) {
    if (t < PHYS_CW_ARGS + 4) work[t] = 0;   // (+ 3: the leftovers' cursor, `flat`)
}

// The pairs with contacts their owner keeps, as physColourPairs' first loop (idle, one-sided), into `live`.
kernel void physicsColourStartKernel(constant PhysicsParams&       p        [[buffer(0)]],
                                     device PhysicsPair*           pairs    [[buffer(1)]],
                                     device const uint*            counts   [[buffer(2)]],
                                     device uint*                  live     [[buffer(3)]],
                                     device atomic_uint*           work     [[buffer(4)]],
                                     device const PhysicsBody*     bodies   [[buffer(5)]],
                                     device const uint*            wake     [[buffer(6)]],
                                     constant PhysicsGrab&         grab     [[buffer(7)]],
                                     device const PhysicsContact*  contacts [[buffer(8)]],
                                     device uint*                  marks    [[buffer(9)]],   // per body: its colours, claims (2)
                                     constant uint&                flat     [[buffer(10)]],
                                     uint e [[thread_position_in_grid]])
{
    uint n = p.counts.x;
    if (e >= n * PHYS_PAIRS) return;
    if (e % PHYS_PAIRS == 0) {
        uint i = e / PHYS_PAIRS;
        marks[i] = 0;
        marks[n + i] = PHYS_NONE;
        marks[2 * n + i] = PHYS_NONE;
    }
    bool oneSided = pairs[e].pad == PHYS_ONE_SIDED;
    pairs[e].pad = PHYS_NONE;
    if (!physLive(pairs, counts, e)) return;
    if (physIdle(pairs, bodies, wake, grab, contacts, e)) { pairs[e].pad = PHYS_IDLE; return; }
    // (A colour at a time, the one-sided pairs after the colours, as the CPU: in among them a loose heap stirred. By
    // Jacobi, `flat`, with the rest.)
    if (oneSided && flat == 0) pairs[e].pad = PHYS_LEFTOVER;
    live[atomic_fetch_add_explicit(&work[0], 1u, memory_order_relaxed)] = e;
}

// The live pairs' dispatch: threadgroups of PHYS_CW_WIDTH.
kernel void physicsColourArgsKernel(device uint* work [[buffer(4)]], uint t [[thread_position_in_grid]]) {
    if (t != 0) return;
    work[PHYS_CW_ARGS] = (work[0] + PHYS_CW_WIDTH - 1) / PHYS_CW_WIDTH;
    work[PHYS_CW_ARGS + 1] = 1;
    work[PHYS_CW_ARGS + 2] = 1;
}

// Round r's winners: each uncoloured pair outranking the uncoloured pairs beside it (none once a round left none).
kernel void physicsColourWinKernel(device const PhysicsPair* pairs  [[buffer(1)]],
                                   device const uint*        counts [[buffer(2)]],
                                   device const uint*        live   [[buffer(3)]],
                                   device const uint*        work   [[buffer(4)]],
                                   device uint*              won    [[buffer(5)]],
                                   constant uint&            round  [[buffer(6)]],
                                   uint j [[thread_position_in_grid]])
{
    if (j >= work[0] || (round > 0 && work[round] == 0)) return;
    uint e = live[j], code = pairs[e].partner;
    won[e] = pairs[e].pad == PHYS_NONE && physOutranks(pairs, counts, e / PHYS_PAIRS, e)
             && ((code & PHYS_STATIC) != 0 || physOutranks(pairs, counts, code, e)) ? 1u : 0u;
}

// ...take the lowest colour none beside them has; the rest counted (round r's uncoloured).
kernel void physicsColourTakeKernel(device PhysicsPair*       pairs  [[buffer(1)]],
                                    device const uint*        counts [[buffer(2)]],
                                    device const uint*        live   [[buffer(3)]],
                                    device atomic_uint*       work   [[buffer(4)]],
                                    device const uint*        won    [[buffer(5)]],
                                    constant uint&            round  [[buffer(6)]],
                                    uint j [[thread_position_in_grid]])
{
    if (j >= atomic_load_explicit(&work[0], memory_order_relaxed)) return;
    if (round > 0 && atomic_load_explicit(&work[round], memory_order_relaxed) == 0) return;
    uint e = live[j], code = pairs[e].partner;
    if (won[e] != 0) {
        uint used = physColoursAround(pairs, counts, e / PHYS_PAIRS, e);
        if ((code & PHYS_STATIC) == 0) used |= physColoursAround(pairs, counts, code, e);
        pairs[e].pad = ctz(~used);
    } else if (pairs[e].pad == PHYS_NONE) {
        atomic_fetch_add_explicit(&work[1 + round], 1u, memory_order_relaxed);
    }
}

// Round r (greedy, the GPU's own colours: not the CPU's): each uncoloured live pair, the one-sided ones too, takes
// the lowest colour neither of its bodies has yet (`marks`: per body its colours, then two arrays of claims, one a
// round in turn) and claims both bodies with (colour, entry); it keeps the colour if it holds both claims
// (physicsColourCommitKernel). The lowest claim of all always holds, so each round colours some, and the same ones
// whatever order the threads run in. A pair whose bodies have every colour is left over (the extra colours, then one
// after another). Against rounds of pairs that outrank their neighbours (one colour a pair a round, 64 rounds as
// dispatches, the one-sided pairs left to one thread's extra colours): fewer colours, and fewer rounds.
constant uint PHYS_GREEDY_ROUNDS = 48;   // PhysicsGPU.greedyRounds

kernel void physicsColourPickKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                    device const PhysicsPair* pairs  [[buffer(1)]],
                                    device const uint*        live   [[buffer(3)]],
                                    device const uint*        work   [[buffer(4)]],
                                    device uint*              won    [[buffer(5)]],   // per entry its claim
                                    constant uint&            round  [[buffer(6)]],
                                    device atomic_uint*       marks  [[buffer(9)]],
                                    uint j [[thread_position_in_grid]])
{
    if (j >= work[0] || (round > 0 && work[round] == 0)) return;
    uint e = live[j];
    if (pairs[e].pad != PHYS_NONE) return;
    uint n = p.counts.x, i = e / PHYS_PAIRS, code = pairs[e].partner;
    bool both = (code & PHYS_STATIC) == 0;
    uint used = atomic_load_explicit(&marks[i], memory_order_relaxed) | (both ? atomic_load_explicit(&marks[code], memory_order_relaxed) : 0u);
    if (used == 0xFFFFFFFFu) { won[e] = PHYS_NONE; return; }
    uint key = (ctz(~used) << 24) | e;   // (entries under 2^24)
    device atomic_uint* claims = marks + (1 + (round & 1u)) * n;
    atomic_fetch_min_explicit(&claims[i], key, memory_order_relaxed);
    if (both) atomic_fetch_min_explicit(&claims[code], key, memory_order_relaxed);
    won[e] = key;
}

// ...those that hold both claims take their colour; the next round's claims cleared; the rest counted (round r's
// uncoloured, work[1 + r]).
kernel void physicsColourCommitKernel(constant PhysicsParams&   p      [[buffer(0)]],
                                      device PhysicsPair*       pairs  [[buffer(1)]],
                                      device const uint*        live   [[buffer(3)]],
                                      device atomic_uint*       work   [[buffer(4)]],
                                      device const uint*        won    [[buffer(5)]],
                                      constant uint&            round  [[buffer(6)]],
                                      device atomic_uint*       marks  [[buffer(9)]],
                                      uint j [[thread_position_in_grid]])
{
    if (j >= atomic_load_explicit(&work[0], memory_order_relaxed)) return;
    if (round > 0 && atomic_load_explicit(&work[round], memory_order_relaxed) == 0) return;
    uint e = live[j];
    if (pairs[e].pad != PHYS_NONE) return;
    uint n = p.counts.x, i = e / PHYS_PAIRS, code = pairs[e].partner, key = won[e];
    bool both = (code & PHYS_STATIC) == 0;
    device atomic_uint* claims = marks + (1 + (round & 1u)) * n;
    device atomic_uint* next = marks + (1 + ((round + 1) & 1u)) * n;
    atomic_store_explicit(&next[i], PHYS_NONE, memory_order_relaxed);
    if (both) atomic_store_explicit(&next[code], PHYS_NONE, memory_order_relaxed);
    if (key == PHYS_NONE) { pairs[e].pad = PHYS_LEFTOVER; return; }
    bool holds = atomic_load_explicit(&claims[i], memory_order_relaxed) == key
                 && (!both || atomic_load_explicit(&claims[code], memory_order_relaxed) == key);
    if (!holds) { atomic_fetch_add_explicit(&work[1 + round], 1u, memory_order_relaxed); return; }
    uint c = key >> 24;
    pairs[e].pad = c;
    atomic_fetch_or_explicit(&marks[i], 1u << c, memory_order_relaxed);
    if (both) atomic_fetch_or_explicit(&marks[code], 1u << c, memory_order_relaxed);
}

// What the rounds left over, and each colour's count.
kernel void physicsColourCountKernel(device PhysicsPair* pairs [[buffer(1)]],
                                     device const uint*  live  [[buffer(3)]],
                                     device atomic_uint* work  [[buffer(4)]],
                                     uint j [[thread_position_in_grid]])
{
    if (j >= atomic_load_explicit(&work[0], memory_order_relaxed)) return;
    uint e = live[j];
    if (pairs[e].pad == PHYS_NONE) pairs[e].pad = PHYS_LEFTOVER;
    if (pairs[e].pad == PHYS_LEFTOVER) atomic_fetch_add_explicit(&work[PHYS_CW_LEFT], 1u, memory_order_relaxed);
    else atomic_fetch_add_explicit(&work[PHYS_CW_COLOUR + pairs[e].pad], 1u, memory_order_relaxed);
}

// Where each colour starts in `order` (as physColourPairs writes `colouring`), each colour's cursor there.
// `flat` (the tail by Jacobi: PhysicsGPU.jacobi): no extra colours; what the rounds left goes to the tail's list as
// it is (physicsColourScatterKernel), in no order (the tail's sums are in entry order: physicsJacobiApplyKernel).
kernel void physicsColourStartsKernel(device uint* work [[buffer(4)]], device uint* colouring [[buffer(7)]],
                                      constant uint& flat [[buffer(10)]],
                                      uint t [[thread_position_in_grid]])
{
    if (t != 0) return;
    uint at = 0, colours = 0;
    for (uint c = 0; c < PHYS_COLOURS; ++c) {
        colouring[c] = at;
        uint k = work[PHYS_CW_COLOUR + c];
        if (k > 0) colours = c + 1;
        work[PHYS_CW_COLOUR + c] = at;
        at += k;
    }
    colouring[PHYS_COLOURS] = at;
    for (uint c = colours; c < PHYS_COLOURS; ++c) colouring[c] = at;
    colouring[PHYS_COLOURS + 1] = colours;
    colouring[PHYS_COLOURS + 2] = work[PHYS_CW_LEFT];
    if (flat == 0) return;
    for (uint c = 0; c <= PHYS_COLOURS; ++c) colouring[PHYS_COLOURS + 3 + c] = at;
    colouring[2 * PHYS_COLOURS + 4] = 0;
}

kernel void physicsColourScatterKernel(constant PhysicsParams&   p     [[buffer(0)]],
                                       device const PhysicsPair* pairs [[buffer(1)]],
                                       device const uint*        live  [[buffer(3)]],
                                       device atomic_uint*       work  [[buffer(4)]],
                                       device uint*              won   [[buffer(5)]],
                                       device uint*              order [[buffer(8)]],
                                       constant uint&            flat  [[buffer(10)]],
                                       uint j [[thread_position_in_grid]])
{
    if (j >= atomic_load_explicit(&work[0], memory_order_relaxed)) return;
    uint e = live[j], c = pairs[e].pad;
    if (c < PHYS_COLOURS) order[atomic_fetch_add_explicit(&work[PHYS_CW_COLOUR + c], 1u, memory_order_relaxed)] = e;
    else if (flat != 0 && c == PHYS_LEFTOVER) {
        uint k = atomic_fetch_add_explicit(&work[PHYS_CW_ARGS + 3], 1u, memory_order_relaxed);
        if (p.counts.x + k < p.counts.x * PHYS_PAIRS) won[p.counts.x + k] = e;
    }
}

// The extra colours (physColourExtra): one threadgroup.
kernel void physicsColourExtraKernel(constant PhysicsParams& p         [[buffer(0)]],
                                     device PhysicsPair*     pairs     [[buffer(1)]],
                                     device const uint*      counts    [[buffer(2)]],
                                     device uint*            live      [[buffer(3)]],
                                     device uint*            won       [[buffer(5)]],
                                     device uint*            colouring [[buffer(7)]],
                                     device uint*            order     [[buffer(8)]],
                                     uint t [[thread_index_in_threadgroup]],
                                     uint width [[threads_per_threadgroup]])
{
    threadgroup uint scratch[1024];
    physColourExtra(pairs, counts, order, won, live, colouring, p.counts.x * PHYS_PAIRS, t, width, p.counts.x, scratch);
}

// The pairs the colouring left, one after another in entry order, by thread 0.
inline bool physLeftover(device const PhysicsPair* pairs, uint e) { return pairs[e].pad == PHYS_LEFTOVER; }

// PhysicsCPU.still.
inline bool physStill(PhysicsBody b, float4 position, float4 rotation, constant PhysicsParams& p) {
    float moved = length(b.position.xyz - position.xyz);
    float3 turn = quatMul(b.rotation, physConj(rotation)).xyz;
    float sine = length(turn);
    if (!(moved < p.sleep.x * p.grid.w)) return false;
    if (!(sine > 1e-9f)) return true;
    float w = physTurnWeight(b, turn / sine);
    return !(w > 0.0f) || 2.0f * sine * min(sqrt(b.position.w / w), PHYS_GYRATION) < p.sleep.y * p.grid.w;
}

// PhysicsCPU.near: rubble b has stayed near its anchor (`position`, `rotation`) for the sleep time's worth of speed.
inline bool physNear(PhysicsBody b, float4 position, float4 rotation, constant PhysicsParams& p) {
    float moved = length(b.position.xyz - position.xyz);
    if (!(moved < p.sleep.x * p.sleep.z)) return false;
    float3 turn = quatMul(b.rotation, physConj(rotation)).xyz;
    float sine = length(turn);
    if (!(sine > 1e-9f)) return true;
    float w = physTurnWeight(b, turn / sine);
    return !(w > 0.0f) || 2.0f * sine * min(sqrt(b.position.w / w), PHYS_GYRATION) < p.sleep.y * p.sleep.z;
}

// PhysicsCPU.motion: how fast body b's mass went over a step from (`position`, `rotation`) in h.
inline float4 physMotion(PhysicsBody b, float4 position, float4 rotation, float h) {
    float moved = length(b.position.xyz - position.xyz);
    float3 turn = quatMul(b.rotation, physConj(rotation)).xyz;
    float sine = length(turn);
    if (!(sine > 1e-9f)) return float4(moved / h, 0.0f, 0.0f, 0.0f);
    float w = physTurnWeight(b, turn / sine);
    return float4(moved / h, w > 0.0f ? 2.0f * sine * min(sqrt(b.position.w / w), PHYS_GYRATION) / h : 0.0f, 0.0f, 0.0f);
}

// MARK: - Particles' substeps

inline void physIntegrateParticle(constant PhysicsParams& p, device PhysicsParticle* particles, uint i) {
    PhysicsParticle q = particles[i];
    if (!(q.prevPosition.w > 0.0f)) return;   // a pinned cloth vertex stays
    float h = p.gravity.w;
    q.prevPosition = float4(q.position.xyz, q.prevPosition.w);
    float rate = (q.info.y & PHYS_CLOTH) != 0 ? p.particleGrid.z : (q.info.y & PHYS_SOFT) != 0 ? p.softDamping.x : 0.0f;
    float drag = max(1.0f - rate * h, 0.0f);
    float3 v = q.velocity.xyz * drag + p.gravity.xyz * h;
    float speed = length(v);
    if (speed > p.grid.z) v *= p.grid.z / speed;
    q.velocity = float4(v, q.velocity.w);
    q.position = float4(q.position.xyz + v * h, q.position.w);
    particles[i] = q;
}

// PhysicsCPU.particlePush.
inline float3 physParticlePush(float3 n, float overlap, float3 slide, float friction) {
    float3 push = n * overlap;
    float3 tangent = slide - n * dot(slide, n);
    float l = length(tangent);
    if (l > 1e-7f) push -= tangent * min(friction * overlap / l, 1.0f);
    return push;
}

// PhysicsCPU.solveParticles for particle i: from `src`, into `dst`, against the bodies as they are now.
inline void physSolveParticle(constant PhysicsParams& p, PhysicsShapes w, device const PhysicsParticle* src,
                              device PhysicsParticle* dst, device const uint* neighbours, device const uint* counts,
                              device const uint* colliders, device const uint* colliderCounts,
                              device const PhysicsBody* bodies, device const PhysicsBody* statics, uint i) {
    float h = p.gravity.w;
    PhysicsParticle q = src[i];
    if (!(q.prevPosition.w > 0.0f)) { dst[i] = q; return; }
    float3 x = q.position.xyz, moved = x - q.prevPosition.xyz;
    float wq = q.prevPosition.w;
    bool soft = (q.info.y & PHYS_SOFT) != 0;
    float cap = (soft ? PHYS_SOFT_PUSH_SPEED : PHYS_PUSH_SPEED) * h;
    float3 shared = float3(0.0f);
    float sharedCount = 0.0f;
    for (uint n = 0; n < counts[i]; ++n) {
        PhysicsParticle o = src[neighbours[i * PHYS_NEIGHBOURS + n]];
        float3 d = x - o.position.xyz;
        float dist = length(d);
        float overlap = min(q.position.w + o.position.w - dist, cap);
        if (!(overlap > 0.0f) || !(dist > 1e-6f)) continue;
        float share = wq / (wq + o.prevPosition.w);
        float3 slide = moved - (o.position.xyz - o.prevPosition.xyz);
        shared += physParticlePush(d / dist, overlap, slide, sqrt(q.velocity.w * o.velocity.w)) * share;
        sharedCount += 1.0f;
    }
    float3 held = float3(0.0f);
    float heldCount = 0.0f;
    bool shoved = false;
    for (uint n = 0; n < colliderCounts[i]; ++n) {
        PhysicsBody b = physPartner(colliders[i * PHYS_COLLIDERS + n], bodies, statics);
        PhysPose pose = physPose(b);
        uint shape = b.info.x;
        float3 local = pose.toBody(x);
        float depth = physDistance(w, shape, local) - q.position.w;
        if (!(depth < 0.0f)) continue;
        float3 normal = pose.direction(physGradient(w, shape, local));
        float3 surface = b.velocity.xyz + cross(b.angular.xyz, x - pose.position);
        held += physParticlePush(normal, min(-depth, cap), moved - surface * h, sqrt(q.velocity.w * b.velocity.w));
        heldCount += 1.0f;
        shoved = shoved || physMoves(b);
    }
    float3 y = x;
    if (sharedCount > 0.0f) y += soft ? shared : shared / sharedCount;
    if (heldCount > 0.0f) y += soft ? held : held / heldCount;
    // PhysicsCPU.rests.
    if (sharedCount + heldCount > 0.0f && !shoved && (q.info.y & (PHYS_CLOTH | PHYS_SOFT)) == 0 && length(y - q.prevPosition.xyz) < p.particleGrid.w * h) {
        y = q.prevPosition.xyz;
    }
    q.position = float4(y, q.position.w);
    q.velocity = float4((y - q.prevPosition.xyz) / h, q.velocity.w);
    dst[i] = q;
}

// PhysicsCPU.solveCloth for one constraint: an XPBD distance constraint, in place (its colour's others share no vertex),
// a soft body's damped along it.
inline void physSolveConstraint(device PhysicsParticle* particles, PhysicsConstraint k, constant PhysicsParams& p) {
    float h = p.gravity.w;
    PhysicsParticle a = particles[k.a], b = particles[k.b];
    float wa = a.prevPosition.w, wb = b.prevPosition.w;
    if (!(wa + wb > 0.0f)) return;
    float3 d = a.position.xyz - b.position.xyz;
    float l = length(d);
    if (!(l > 1e-9f)) return;
    float3 n = d / l;
    float gamma = (a.info.y & PHYS_SOFT) != 0 ? k.compliance * p.softDamping.y / h : 0.0f;
    float moved = dot(n, (a.position.xyz - a.prevPosition.xyz) - (b.position.xyz - b.prevPosition.xyz));
    float lambda = (-(l - k.rest) - gamma * moved) / ((1.0f + gamma) * (wa + wb) + k.compliance / (h * h));
    float3 push = n * lambda;
    particles[k.a].position.xyz += push * wa;
    particles[k.b].position.xyz -= push * wb;
}

// PhysicsWorld.solveFibre: a muscle's tet's fibre, before its volume (the same thread).
inline void physSolveFibre(device PhysicsParticle* particles, PhysicsTet t, float h, device const float4* flesh, PhysicsFleshHeader hd) {
    PhysicsFleshFibre f = ((device const PhysicsFleshFibre*)(flesh + hd.at.w))[t.fibre - 1];
    float activation = ((device const float*)(flesh + hd.at.z))[f.muscle];
    uint id[4] = {t.ids.x, t.ids.y, t.ids.z, t.ids.w};
    float3 x[4];
    float w[4];
    for (uint k = 0; k < 4; ++k) { x[k] = particles[id[k]].position.xyz; w[k] = particles[id[k]].prevPosition.w; }
    float3 v = (x[1] - x[0]) * f.g.x + (x[2] - x[0]) * f.g.y + (x[3] - x[0]) * f.g.z;
    float l = length(v);
    if (!(l > 1e-9f)) return;
    float3 n = v / l;
    float3 g[4] = {-(f.g.x + f.g.y + f.g.z) * n, f.g.x * n, f.g.y * n, f.g.z * n};
    float alpha = f.compliance / (h * h), gamma = f.compliance * t.damping / h;
    float sum = 0.0f, moved = 0.0f;
    for (uint k = 0; k < 4; ++k) {
        sum += w[k] * length_squared(g[k]);
        moved += dot(g[k], x[k] - particles[id[k]].prevPosition.xyz);
    }
    float denominator = (1.0f + gamma) * sum + alpha;
    if (!(denominator > 1e-12f)) return;
    float lambda = (-(l - (1.0f - f.g.w * activation)) - gamma * moved) / denominator;
    for (uint k = 0; k < 4; ++k) particles[id[k]].position.xyz += g[k] * (lambda * w[k]);
}

// PhysicsWorld.solveTet: a tet's volume (six times it, (a x b) . c), in place, damped along its gradient.
inline void physSolveTet(device PhysicsParticle* particles, PhysicsTet t, float h, device const float4* flesh, PhysicsFleshHeader hd) {
    if (t.fibre != 0) physSolveFibre(particles, t, h, flesh, hd);   // the fibre first, the volume last
    uint id[4] = {t.ids.x, t.ids.y, t.ids.z, t.ids.w};
    float3 x[4];
    float w[4];
    for (uint k = 0; k < 4; ++k) { x[k] = particles[id[k]].position.xyz; w[k] = particles[id[k]].prevPosition.w; }
    float3 a = x[1] - x[0], b = x[2] - x[0], c = x[3] - x[0];
    float3 g1 = cross(b, c), g2 = cross(c, a), g3 = cross(a, b);
    float3 g[4] = {-(g1 + g2 + g3), g1, g2, g3};
    float alpha = t.compliance / (h * h), gamma = t.compliance * t.damping / h;
    float sum = 0.0f, moved = 0.0f;
    for (uint k = 0; k < 4; ++k) {
        sum += w[k] * length_squared(g[k]);
        moved += dot(g[k], x[k] - particles[id[k]].prevPosition.xyz);
    }
    float denominator = (1.0f + gamma) * sum + alpha;
    if (!(denominator > 1e-12f)) return;
    float lambda = (-(dot(g3, c) - t.rest) - gamma * moved) / denominator;
    for (uint k = 0; k < 4; ++k) particles[id[k]].position.xyz += g[k] * (lambda * w[k]);
}

// MARK: - Flesh (PhysicsFlesh.swift, PhysicsSkin.swift)

// PhysicsWorld.activation: muscle m's, into the activations.
inline void physActivate(device float4* flesh, PhysicsFleshHeader hd, device const PhysicsBody* bodies, uint m) {
    PhysicsMuscle muscle = ((device const PhysicsMuscle*)(flesh + hd.at.y))[m];
    float3 u = quatRotate(bodies[muscle.bodyA].rotation, muscle.axisA.xyz), v = quatRotate(bodies[muscle.bodyB].rotation, muscle.axisB.xyz);
    float angle = atan2(length(cross(u, v)), dot(u, v));
    float f = (angle - muscle.range.x) / (muscle.range.y - muscle.range.x);
    ((device float*)(flesh + hd.at.z))[m] = muscle.range.z * min(max(f, 0.0f), 1.0f);
}

// PhysicsWorld.pin: pin k's particle held to where its bones put it.
inline void physPin(device PhysicsParticle* particles, device const float4* flesh, PhysicsFleshHeader hd,
                    device const PhysicsBody* bodies, uint k, float h) {
    PhysicsFleshPin pin = ((device const PhysicsFleshPin*)(flesh + hd.at2.x))[k];
    PhysicsBody a = bodies[pin.bodyA], b = bodies[pin.bodyB];
    float3 target = (a.position.xyz + quatRotate(a.rotation, pin.restA.xyz)) * pin.restA.w
                  + (b.position.xyz + quatRotate(b.rotation, pin.restB.xyz)) * pin.restB.w;
    PhysicsParticle q = particles[pin.particle];
    float w = q.prevPosition.w;
    if (w > 0.0f) {
        float s = w / (w + pin.compliance / (h * h));
        q.position = float4(q.position.xyz + (target - q.position.xyz) * s, q.position.w);
    } else {
        q.prevPosition = float4(q.position.xyz, 0.0f);
        q.position = float4(target, q.position.w);
        q.velocity = float4((target - q.prevPosition.xyz) / h, q.velocity.w);
    }
    particles[pin.particle] = q;
}

// PhysicsWorld.inTet.
inline float3 physInTet(device const PhysicsParticle* particles, uint4 ids, float4 bary) {
    float3 x0 = particles[ids.x].position.xyz;
    return x0 + (particles[ids.y].position.xyz - x0) * bary.x + (particles[ids.z].position.xyz - x0) * bary.y
              + (particles[ids.w].position.xyz - x0) * bary.z;
}

// PhysicsWorld.solveSkin for attachment k: its skin particle held to the flesh.
inline void physSkinHold(device PhysicsParticle* particles, device const float4* flesh, PhysicsFleshHeader hd, uint k, float h) {
    PhysicsSkinAttach a = ((device const PhysicsSkinAttach*)(flesh + hd.at2.y))[k];
    float w = particles[a.particle].prevPosition.w;
    if (!(w > 0.0f)) return;
    float3 target = physInTet(particles, a.ids, a.bary), deep = physInTet(particles, a.ids, a.deep);
    float3 up = target - deep;
    float l = length(up);
    float3 n = l > 1e-9f ? up / l : float3(0.0f);
    float3 x = particles[a.particle].position.xyz;
    float3 y = x - n * (dot(x - target, n) * (w / (w + a.compliance / (h * h))));
    float3 d = y - target;
    y -= (d - n * dot(d, n)) * (w / (w + a.deep.w / (h * h)));
    d = y - target;
    float3 across = d - n * dot(d, n);
    float slide = length(across);
    if (slide > a.bary.w) y -= across * (1.0f - a.bary.w / slide);
    particles[a.particle].position.xyz = y;
}

// A run of substeps, then (the step's last) the settling, in one threadgroup: its threads take the bodies, the
// particles or a colour's pairs in turn, and a barrier between the stages stands in for the dispatch boundary (as
// dispatches of their own, 16 substeps' stages took 6.6 ms for 96 bodies on the M1 Max). First the pairs the narrow
// phase just found are coloured (the step's first run); then each substep solves them a colour at a time, in place
// (PhysicsCPU.step).
kernel void physicsSubstepsKernel(constant PhysicsParams&   p        [[buffer(0)]],
                                  device PhysicsBody*       bodies   [[buffer(1)]],
                                  device float4*            start    [[buffer(2)]],   // per body: the step's first pose
                                  device const PhysicsBody* statics  [[buffer(3)]],
                                  device PhysicsPair*       pairs    [[buffer(4)]],
                                  device const uint*        counts   [[buffer(5)]],
                                  device PhysicsContact*    contacts [[buffer(6)]],
                                  device uint*              wake     [[buffer(7)]],
                                  constant PhysicsGroup&    group    [[buffer(8)]],
                                  device uint*              order    [[buffer(9)]],
                                  device uint*              won      [[buffer(10)]],
                                  device uint*              live     [[buffer(11)]],
                                  device uint*              colouring [[buffer(23)]],
                                  constant PhysicsGrab&     grab     [[buffer(24)]],
                                  device PhysicsParticle*   particles [[buffer(12)]],
                                  device PhysicsParticle*   particlesOut [[buffer(13)]],
                                  device const uint*        neighbours [[buffer(14)]],
                                  device const uint*        neighbourCounts [[buffer(15)]],
                                  device const uint*        colliders [[buffer(16)]],
                                  device const uint*        colliderCounts [[buffer(17)]],
                                  device const PhysicsShape* shapes [[buffer(18)]],
                                  device const float4*      samples [[buffer(19)]],
                                  device const SDFScene&    sdf [[buffer(20)]],
                                  device const PhysicsConstraint* constraints [[buffer(21)]],
                                  device const uint*        colourStarts [[buffer(22)]],
                                  device const PhysicsJoint* joints [[buffer(25)]],
                                  device const uint*        jointStarts [[buffer(26)]],
                                  device const uint2*       ragdolls [[buffer(27)]],   // first body, count
                                  device const PhysicsTables& tables [[buffer(28)]],   // the tets, their colours, welds, fracture
                                  device float4*            flesh [[buffer(30)]],   // PhysicsFleshHeader, then its parts
                                  device float4*            sleep [[buffer(29)]],   // with fractured objects: physSettleHeap
                                  uint t [[thread_index_in_threadgroup]],
                                  uint width [[threads_per_threadgroup]])
{
    uint n = p.counts.x, np = p.particles.x, entries = n * PHYS_PAIRS;
    PhysicsFleshHeader hd = *(device const PhysicsFleshHeader*)flesh;   // (its clock moves on after the step's last run)
    PhysicsShapes w = {shapes, samples, sdf};
    threadgroup atomic_uint tally[2], perColour[PHYS_COLOURS];
    threadgroup uint scratch[1024];   // (physColourPairs: each thread's left-over pairs)
    bool fractured = tables.flags.x != 0, wide = group.wide != 0;
    bool loose = fractured && tables.loose.flags.x != 0.0f;   // (the loose links after the colours: physSolveLinks)
    if (group.first == 0) {
        // A ragdoll wakes whole (PhysicsCPU.wake): if any of its bodies is awake, woken or held, the rest wake. (Before
        // the colours: with fractured objects, a pair of bodies that wake takes one, PhysicsCPU.idle.)
        for (uint r = t; r < p.cloth.w; r += width) {
            uint first = ragdolls[r].x, end = first + ragdolls[r].y;
            bool any = false;
            for (uint i = first; i < end && !any; ++i) {
                any = physMoves(bodies[i]) || wake[i] != 0 || (grab.target.w > 0.0f && grab.body == i);
            }
            if (!any) continue;
            for (uint i = first; i < end; ++i) if ((bodies[i].info.y & PHYS_ASLEEP) != 0) wake[i] = 1;
        }
        threadgroup_barrier(mem_flags::mem_device);
        if (!wide) physColourPairs(pairs, counts, order, won, live, colouring, tally, perColour, entries, t, width, fractured, n, scratch,
                                   bodies, wake, grab, contacts);
    }
    uint colours = colouring[PHYS_COLOURS + 1];
    bool leftovers = colouring[PHYS_COLOURS + 2] != 0;
    device const uint* starts = colouring;
    uint more = fractured ? colouring[2 * PHYS_COLOURS + 4] : 0u;   // (the left-over pairs' colours)
    device const uint* moreStarts = colouring + PHYS_COLOURS + 3;
    if (group.first == 0) {
        for (uint i = t; i < n; i += width) {
            start[2 * i] = bodies[i].position;
            start[2 * i + 1] = bodies[i].rotation;
        }
        threadgroup_barrier(mem_flags::mem_device);
    }
    // The particles take the same substeps, their stages beside the bodies' (one-way: against the bodies as this
    // substep moved them, before their contacts push them apart).
    for (uint s = 0; s < group.count; ++s) {
        for (uint i = t; i < n; i += width) {
            bool held = grab.target.w > 0.0f && grab.body == i;
            physIntegrate(p, bodies, wake, i, held, flesh, hd, hd.more.z, float(group.first + s + 1) / p.softDamping.z);
            if (held) physHold(bodies, grab, i);
        }
        for (uint i = t; i < np; i += width) physIntegrateParticle(p, particles, i);
        threadgroup_barrier(mem_flags::mem_device);
        // The muscles' activations and the flesh held to its bones, where this substep moved them (PhysicsWorld.solveFlesh).
        if (hd.counts.z + hd.counts.w > 0) {
            for (uint m = t; m < hd.counts.z; m += width) physActivate(flesh, hd, bodies, m);
            for (uint k = t; k < hd.counts.w; k += width) physPin(particles, flesh, hd, bodies, k, p.gravity.w);
            threadgroup_barrier(mem_flags::mem_device);
        }
        // The cloths' constraints, a colour at a time (PhysicsCPU.solveCloth).
        for (uint c = 0; c < p.cloth.y; ++c) {
            for (uint k = colourStarts[c] + t; k < colourStarts[c + 1]; k += width) physSolveConstraint(particles, constraints[k], p);
            threadgroup_barrier(mem_flags::mem_device);
        }
        // The soft bodies' tets, a colour at a time (PhysicsWorld.solveTets).
        for (uint c = 0; c < p.soft.y; ++c) {
            for (uint k = tables.tetStarts[c] + t; k < tables.tetStarts[c + 1]; k += width) physSolveTet(particles, tables.tets[k], p.gravity.w, flesh, hd);
            threadgroup_barrier(mem_flags::mem_device);
        }
        // The skin held to the flesh (PhysicsWorld.solveSkin): one attachment a skin particle.
        if (hd.more.y > 0) {
            for (uint k = t; k < hd.more.y; k += width) physSkinHold(particles, flesh, hd, k, p.gravity.w);
            threadgroup_barrier(mem_flags::mem_device);
        }
        for (uint i = t; i < np; i += width) {
            physSolveParticle(p, w, particles, particlesOut, neighbours, neighbourCounts, colliders, colliderCounts, bodies, statics, i);
        }
        threadgroup_barrier(mem_flags::mem_device);
        // The joints, a colour at a time, then the contacts (PhysicsCPU.solvePositions).
        for (uint pass = 0; pass < PHYS_JOINT_ITERATIONS; ++pass) {
            for (uint c = 0; c < p.cloth.z; ++c) {
                for (uint k = jointStarts[c] + t; k < jointStarts[c + 1]; k += width) physSolveJoint(bodies, joints[k]);
                threadgroup_barrier(mem_flags::mem_device);
            }
        }
        for (uint c = 0; c < colours; ++c) {
            if (tables.flags.x != 0) {
                for (uint j = starts[c] + t; j < starts[c + 1]; j += width) physPushFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
            } else {
                for (uint j = starts[c] + t; j < starts[c + 1]; j += width) physPushPair(p, bodies, statics, pairs, contacts, order[j]);
            }
            threadgroup_barrier(mem_flags::mem_device);
        }
        for (uint c = 0; c < more; ++c) {
            for (uint j = moreStarts[c] + t; j < moreStarts[c + 1]; j += width) physPushFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
            threadgroup_barrier(mem_flags::mem_device);
        }
        if (leftovers) {
            if (t == 0) {
                if (fractured) {   // (their list: physColourPairs. A scan of every entry, a substep, took a second a step)
                    for (uint r = 0; r < colouring[PHYS_COLOURS + 2]; ++r) physPushFracturePair(p, bodies, statics, pairs, contacts, won[n + r], tables);
                } else {
                    for (uint e = 0; e < entries; ++e) {
                        if (!physLeftover(pairs, e)) continue;
                        physPushPair(p, bodies, statics, pairs, contacts, e);
                    }
                }
            }
            threadgroup_barrier(mem_flags::mem_device);
        }
        if (loose) physSolveLinks(bodies, tables, p.gravity.w, p.softDamping.z, false, t, width);
        for (uint i = t; i < n; i += width) physTakeVelocities(p, bodies, i);
        for (uint i = t; i < np; i += width) particles[i] = particlesOut[i];
        threadgroup_barrier(mem_flags::mem_device);
        for (uint c = 0; c < colours; ++c) {
            if (tables.flags.x != 0) {
                for (uint j = starts[c] + t; j < starts[c + 1]; j += width) physKickFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
            } else {
                for (uint j = starts[c] + t; j < starts[c + 1]; j += width) physKickPair(p, bodies, statics, pairs, contacts, order[j]);
            }
            threadgroup_barrier(mem_flags::mem_device);
        }
        for (uint c = 0; c < more; ++c) {
            for (uint j = moreStarts[c] + t; j < moreStarts[c + 1]; j += width) physKickFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
            threadgroup_barrier(mem_flags::mem_device);
        }
        if (leftovers) {
            if (t == 0) {
                if (fractured) {
                    for (uint r = 0; r < colouring[PHYS_COLOURS + 2]; ++r) physKickFracturePair(p, bodies, statics, pairs, contacts, won[n + r], tables);
                } else {
                    for (uint e = 0; e < entries; ++e) {
                        if (!physLeftover(pairs, e)) continue;
                        physKickPair(p, bodies, statics, pairs, contacts, e);
                    }
                }
            }
            threadgroup_barrier(mem_flags::mem_device);
        }
        if (loose) physSolveLinks(bodies, tables, p.gravity.w, p.softDamping.z, true, t, width);
        for (uint c = 0; c < p.cloth.z; ++c) {
            for (uint k = jointStarts[c] + t; k < jointStarts[c + 1]; k += width) physDampJoint(bodies, joints[k], p.gravity.w);
            threadgroup_barrier(mem_flags::mem_device);
        }
    }
    if (group.last == 0) return;
    // PhysicsCPU.settle: the timers, then who sleeps (a sleeping body's timer is past the sleep time, so a partner
    // falling asleep beside it reads the same either way).
    // With fractured objects (PhysicsCPU.settle): rubble is still while it stays near where its still time began
    // (`sleep`: its anchor's position and rotation, its motion over this step, its first position, four a body).
    for (uint i = t; i < n; i += width) {
        PhysicsBody b = bodies[i];
        if (!fractured) {
            if (physMoves(b)) bodies[i].prevPosition.w = physStill(b, start[2 * i], start[2 * i + 1], p) ? b.prevPosition.w + p.grid.w : 0.0f;
            continue;
        }
        device float4* st = sleep + 4 * i;
        if (!physMoves(b)) { st[2] = float4(0.0f); continue; }
        float4 motion = physMotion(b, start[2 * i], start[2 * i + 1], p.grid.w);
        float timer = b.prevPosition.w;
        if (!physRubble(b, st[3])) {
            timer = physStill(b, start[2 * i], start[2 * i + 1], p) ? timer + p.grid.w : 0.0f;
            st[0] = b.position;
            st[1] = b.rotation;
        } else if (timer > 0.0f && physNear(b, st[0], st[1], p)) {
            timer += p.grid.w;
        } else {
            if (timer > 0.0f && timer <= p.sleep.z * 0.5f) motion.z = 1.0f;   // (it moves on: PhysicsCPU.settle)
            if (timer > 0.0f) motion.w = 1.0f;                                 // (it left its place)
            timer = p.grid.w;
            st[0] = b.position;
            st[1] = b.rotation;
        }
        st[2] = motion;
        bodies[i].prevPosition.w = timer;
    }
    threadgroup_barrier(mem_flags::mem_device);
    // Who may sleep, into `wake` (free until the next step's link kernel writes it)...
    for (uint i = t; i < n; i += width) {
        PhysicsBody b = bodies[i];
        bool settled = physMoves(b) && b.prevPosition.w > p.sleep.z;
        for (uint k = 0; k < counts[i] && settled; ++k) {
            uint e = i * PHYS_PAIRS + k, partner = pairs[e].partner, link = pairs[e].link;
            if ((partner & PHYS_STATIC) != 0 || link == PHYS_NONE || pairs[link].contacts == 0) continue;
            float4 o = bodies[partner].prevPosition;
            float mass = bodies[partner].position.w;
            settled = !(mass > 0.0f && o.w <= p.sleep.z * 0.5f);
        }
        wake[i] = settled ? 1u : 0u;
    }
    threadgroup_barrier(mem_flags::mem_device);
    // ...a ragdoll whole or not at all...
    for (uint r = t; r < p.cloth.w; r += width) {
        uint first = ragdolls[r].x, end = first + ragdolls[r].y;
        bool all = true;
        for (uint i = first; i < end && all; ++i) all = !physMoves(bodies[i]) || wake[i] != 0;
        if (!all) for (uint i = first; i < end; ++i) wake[i] = 0;
    }
    threadgroup_barrier(mem_flags::mem_device);
    // ...and they sleep.
    for (uint i = t; i < n; i += width) {
        PhysicsBody b = bodies[i];
        bool sleeps = wake[i] != 0;
        wake[i] = 0;
        if (!sleeps) continue;
        b.info.y |= PHYS_ASLEEP;
        b.velocity = float4(0.0f, 0.0f, 0.0f, b.velocity.w);
        b.angular = float4(0.0f, 0.0f, 0.0f, b.angular.w);
        bodies[i] = b;
    }
    // The step is done: the kinematic bodies' clock on (everyone read it at the start of the run).
    threadgroup_barrier(mem_flags::mem_device);
    if (t == 0) ((device PhysicsFleshHeader*)flesh)->more.z = hd.more.z + 1;
}

// MARK: The substeps across the GPU (with fractured objects, and nothing but bodies)
//
// physicsSubstepsKernel's stages as dispatches, each over every body or a colour's pairs, the same functions in the
// same order: the same numbers, on every core, not one (a heap's 16 substeps took a core 22 ms). Bound as the
// substeps' kernel binds them; `substep` (8): the substep's index in the step; `colour` (12): which colour, the
// first PHYS_COLOURS the rounds', the next the left-over pairs' (physColourExtra).

kernel void physicsWideStartKernel(constant PhysicsParams&     p      [[buffer(0)]],
                                   device const PhysicsBody*   bodies [[buffer(1)]],
                                   device float4*              start  [[buffer(2)]],
                                   device const PhysicsTables& tables [[buffer(28)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    start[2 * i] = bodies[i].position;
    start[2 * i + 1] = bodies[i].rotation;
    if (tables.flags.y != 0) tables.touches[p.counts.x + 1 + i] = 0;   // (physicsTouchCountKernel's counts)
}

kernel void physicsWideIntegrateKernel(constant PhysicsParams& p       [[buffer(0)]],
                                       device PhysicsBody*     bodies  [[buffer(1)]],
                                       device uint*            wake    [[buffer(7)]],
                                       constant uint&          substep [[buffer(8)]],
                                       constant PhysicsGrab&   grab    [[buffer(24)]],
                                       device float4*          flesh   [[buffer(30)]],
                                       uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    PhysicsFleshHeader hd = *(device const PhysicsFleshHeader*)flesh;
    bool held = grab.target.w > 0.0f && grab.body == i;
    physIntegrate(p, bodies, wake, i, held, flesh, hd, hd.more.z, float(substep + 1) / p.softDamping.z);
    if (held) physHold(bodies, grab, i);
}

kernel void physicsWideVelocitiesKernel(constant PhysicsParams& p      [[buffer(0)]],
                                        device PhysicsBody*     bodies [[buffer(1)]],
                                        uint i [[thread_position_in_grid]])
{
    if (i < p.counts.x) physTakeVelocities(p, bodies, i);
}

// Colour c's run of `order` (c < PHYS_COLOURS: the rounds' colours, else the left-over pairs' colour c - PHYS_COLOURS).
inline uint2 physColourRun(device const uint* colouring, uint c) {
    if (c < PHYS_COLOURS) return c < colouring[PHYS_COLOURS + 1] ? uint2(colouring[c], colouring[c + 1]) : uint2(0);
    uint k = c - PHYS_COLOURS;
    return k < colouring[2 * PHYS_COLOURS + 4] ? uint2(colouring[PHYS_COLOURS + 3 + k], colouring[PHYS_COLOURS + 4 + k]) : uint2(0);
}

// The colours dispatched across the GPU: the rounds' first PHYS_WIDE_COLOURS and the left-over pairs' first
// PHYS_WIDE_EXTRA (the colouring hands out its lowest colours first, and they are the big ones: a settled heap's
// first ten held 400 to 3,000 pairs, the rest 1 to 200); the rest by one threadgroup (physicsWideTailKernel), a
// colour at a time: a dispatch costs a few µs however small, and 128 a substep made a collapse slower than one core.
constant uint PHYS_WIDE_COLOURS = 10, PHYS_WIDE_EXTRA = 4;

// The tail's pairs (the kicks by Jacobi: physicsJacobiPushKernel): the rounds' colours past the wide ones, the extra
// colours past theirs (each a run of `order`, the colours one after another), then the leftovers.
inline uint physTailCount(device const uint* colouring) {
    return colouring[PHYS_COLOURS] - colouring[PHYS_WIDE_COLOURS]
         + colouring[2 * PHYS_COLOURS + 3] - colouring[PHYS_COLOURS + 3 + PHYS_WIDE_EXTRA] + colouring[PHYS_COLOURS + 2];
}
inline uint physTailEntry(device const uint* colouring, device const uint* order, device const uint* won, uint bodies, uint j) {
    uint rounds = colouring[PHYS_COLOURS] - colouring[PHYS_WIDE_COLOURS];
    if (j < rounds) return order[colouring[PHYS_WIDE_COLOURS] + j];
    j -= rounds;
    uint extra = colouring[2 * PHYS_COLOURS + 3] - colouring[PHYS_COLOURS + 3 + PHYS_WIDE_EXTRA];
    if (j < extra) return order[colouring[PHYS_COLOURS + 3 + PHYS_WIDE_EXTRA] + j];
    return won[bodies + j - extra];
}
// Whether pair e's colour (`pad`) puts it in the tail.
inline bool physInTail(uint pad) {
    if (pad < PHYS_COLOURS) return pad >= PHYS_WIDE_COLOURS;
    if (pad < 2 * PHYS_COLOURS) return pad - PHYS_COLOURS >= PHYS_WIDE_EXTRA;
    return pad == PHYS_LEFTOVER;
}

// Each colour's dispatch (threadgroups of PHYS_CW_WIDTH), into `args`.
kernel void physicsWideArgsKernel(device const uint*          colouring [[buffer(23)]],
                                  device uint*                args      [[buffer(13)]],
                                  device const PhysicsTables& tables    [[buffer(28)]],
                                  uint t [[thread_position_in_grid]])
{
    if (t == 2 * PHYS_COLOURS + 2) {   // (the loose links' threadgroup, if the step has any: physicsWideTailKernel's 2, 3)
        args[3 * t] = tables.loose.flags.x != 0.0f && tables.links[PHYS_LINK_COLOURS + 3] > 0 ? 1u : 0u;
        args[3 * t + 1] = 1;
        args[3 * t + 2] = 1;
    }
    if (t == 2 * PHYS_COLOURS || t == 2 * PHYS_COLOURS + 1) {   // (by Jacobi: every pair's kicks; the tail's pushes)
        uint n = t == 2 * PHYS_COLOURS ? physSolvedCount(colouring) : physTailCount(colouring);
        args[3 * t] = (n + PHYS_CW_WIDTH - 1) / PHYS_CW_WIDTH;
        args[3 * t + 1] = 1;
        args[3 * t + 2] = 1;
    }
    if (t >= 2 * PHYS_COLOURS) return;
    uint2 run = physColourRun(colouring, t);
    args[3 * t] = (run.y - run.x + PHYS_CW_WIDTH - 1) / PHYS_CW_WIDTH;
    args[3 * t + 1] = 1;
    args[3 * t + 2] = 1;
}

kernel void physicsWidePushKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                  device PhysicsBody*         bodies    [[buffer(1)]],
                                  device const PhysicsBody*   statics   [[buffer(3)]],
                                  device PhysicsPair*         pairs     [[buffer(4)]],
                                  device PhysicsContact*      contacts  [[buffer(6)]],
                                  device const uint*          order     [[buffer(9)]],
                                  constant uint&              colour    [[buffer(12)]],
                                  device const uint*          colouring [[buffer(23)]],
                                  device const PhysicsTables& tables    [[buffer(28)]],
                                  uint j [[thread_position_in_grid]])
{
    uint2 run = physColourRun(colouring, colour);
    if (run.x + j < run.y) physPushFracturePair(p, bodies, statics, pairs, contacts, order[run.x + j], tables);
}

kernel void physicsWideKickKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                  device PhysicsBody*         bodies    [[buffer(1)]],
                                  device const PhysicsBody*   statics   [[buffer(3)]],
                                  device PhysicsPair*         pairs     [[buffer(4)]],
                                  device PhysicsContact*      contacts  [[buffer(6)]],
                                  device const uint*          order     [[buffer(9)]],
                                  constant uint&              colour    [[buffer(12)]],
                                  device const uint*          colouring [[buffer(23)]],
                                  device const PhysicsTables& tables    [[buffer(28)]],
                                  uint j [[thread_position_in_grid]])
{
    uint2 run = physColourRun(colouring, colour);
    if (run.x + j < run.y) physKickFracturePair(p, bodies, statics, pairs, contacts, order[run.x + j], tables);
}


// The colours past those, in order, then what no colour took (their list after the bodies' in `won`), then the loose
// links, by one threadgroup: `colour` 0 the pushes, 1 the kicks; by Jacobi (the rest of the colours, their own
// dispatches) the links alone: 2 their damping, 3 their pulls.
kernel void physicsWideTailKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                  device PhysicsBody*         bodies    [[buffer(1)]],
                                  device const PhysicsBody*   statics   [[buffer(3)]],
                                  device PhysicsPair*         pairs     [[buffer(4)]],
                                  device PhysicsContact*      contacts  [[buffer(6)]],
                                  device const uint*          order     [[buffer(9)]],
                                  device const uint*          won       [[buffer(10)]],
                                  constant uint&              colour    [[buffer(12)]],
                                  device const uint*          colouring [[buffer(23)]],
                                  device const PhysicsTables& tables    [[buffer(28)]],
                                  uint t [[thread_index_in_threadgroup]],
                                  uint width [[threads_per_threadgroup]])
{
    for (uint c = PHYS_WIDE_COLOURS; colour < 2 && c < 2 * PHYS_COLOURS; ++c) {   // (2, 3: the links alone)
        if (c >= PHYS_COLOURS && c < PHYS_COLOURS + PHYS_WIDE_EXTRA) continue;
        uint2 run = physColourRun(colouring, c);
        if (run.x == run.y) continue;   // (the same for every thread: no barrier skipped by some)
        for (uint j = run.x + t; j < run.y; j += width) {
            if (colour == 0) physPushFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
            else physKickFracturePair(p, bodies, statics, pairs, contacts, order[j], tables);
        }
        threadgroup_barrier(mem_flags::mem_device);
    }
    if (t == 0 && colour < 2) {
        uint n = p.counts.x;
        for (uint r = 0; r < colouring[PHYS_COLOURS + 2]; ++r) {
            if (colour == 0) physPushFracturePair(p, bodies, statics, pairs, contacts, won[n + r], tables);
            else physKickFracturePair(p, bodies, statics, pairs, contacts, won[n + r], tables);
        }
    }
    // Then the loose links' pulls (or their damping), as physicsSubstepsKernel.
    if (tables.loose.flags.x == 0.0f) return;
    threadgroup_barrier(mem_flags::mem_device);
    physSolveLinks(bodies, tables, p.gravity.w, p.softDamping.z, colour == 1 || colour == 2, t, width);
}

// MARK: The kicks by Jacobi (PhysicsGPU.jacobi)
//
// The colours' kicks one after another were half a substep's dispatches (14 colours and the tail, each waiting for the
// last). By Jacobi instead: each pair's kicks from the velocities the substep left (its contacts one after the other,
// on its own copies of both bodies), into its entry's slot; then each body takes the mean of the kicks of the pairs it
// is in, their sums in entry order (the same numbers every run). The pushes stay a colour at a time: they hold the
// heaps up (their friction is the static one); the kicks are the restitution, the sliding friction, the rolling.
constant uint PHYS_KICK_A = 1, PHYS_KICK_B = 2, PHYS_KICK_STRUCK = 4;

// Per body how many of the step's coloured pairs it is in (both bodies of each; a static partner not).
kernel void physicsTouchCountKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                    device const PhysicsPair*   pairs     [[buffer(4)]],
                                    device const uint*          order     [[buffer(9)]],
                                    device const uint*          won       [[buffer(10)]],
                                    device const uint*          colouring [[buffer(23)]],
                                    device const PhysicsTables& tables    [[buffer(28)]],
                                    uint j [[thread_position_in_grid]])
{
    uint n = p.counts.x;
    if (j >= physSolvedCount(colouring)) return;
    uint e = physSolved(colouring, order, won, n, j), code = pairs[e].partner;
    device atomic_uint* counts = (device atomic_uint*)(tables.touches + n + 1);
    atomic_fetch_add_explicit(&counts[e / PHYS_PAIRS], 1u, memory_order_relaxed);
    if ((code & PHYS_STATIC) == 0) atomic_fetch_add_explicit(&counts[code], 1u, memory_order_relaxed);
}

// Where each body's run starts (and the end after the last), and its cursor there: one threadgroup, each thread a
// run of bodies.
kernel void physicsTouchStartsKernel(constant PhysicsParams&     p      [[buffer(0)]],
                                     device const PhysicsTables& tables [[buffer(28)]],
                                     uint t [[thread_index_in_threadgroup]],
                                     uint width [[threads_per_threadgroup]])
{
    threadgroup uint scratch[1024];
    uint n = p.counts.x, chunk = (n + width - 1) / width, first = min(t * chunk, n), end = min(first + chunk, n);
    device uint* starts = tables.touches;
    device uint* counts = tables.touches + n + 1;
    uint mine = 0;
    for (uint i = first; i < end; ++i) mine += counts[i];
    scratch[t] = mine;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t == 0) {
        uint at = 0;
        for (uint k = 0; k < width; ++k) { uint c = scratch[k]; scratch[k] = at; at += c; }
        starts[n] = at;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint at = scratch[t];
    for (uint i = first; i < end; ++i) {
        uint c = counts[i];
        starts[i] = at;
        counts[i] = at;   // (now its cursor)
        at += c;
    }
}

kernel void physicsTouchScatterKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                      device const PhysicsPair*   pairs     [[buffer(4)]],
                                      device const uint*          order     [[buffer(9)]],
                                      device const uint*          won       [[buffer(10)]],
                                      device const uint*          colouring [[buffer(23)]],
                                      device const PhysicsTables& tables    [[buffer(28)]],
                                      uint j [[thread_position_in_grid]])
{
    uint n = p.counts.x;
    if (j >= physSolvedCount(colouring)) return;
    uint e = physSolved(colouring, order, won, n, j), code = pairs[e].partner;
    device atomic_uint* cursors = (device atomic_uint*)(tables.touches + n + 1);
    tables.touchList[atomic_fetch_add_explicit(&cursors[e / PHYS_PAIRS], 1u, memory_order_relaxed)] = e;
    if ((code & PHYS_STATIC) == 0) tables.touchList[atomic_fetch_add_explicit(&cursors[code], 1u, memory_order_relaxed)] = e;
}

// Body i's run in entry order (it was in the order the threads came).
kernel void physicsTouchSortKernel(constant PhysicsParams&     p      [[buffer(0)]],
                                   device const PhysicsTables& tables [[buffer(28)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    device uint* list = tables.touchList;
    uint from = tables.touches[i], to = tables.touches[i + 1];
    for (uint r = from + 1; r < to; ++r) {
        uint x = list[r], s = r;
        for (; s > from && list[s - 1] > x; --s) list[s] = list[s - 1];
        list[s] = x;
    }
}

// Pair j's kicks (physKickFracturePair on copies of both bodies, their velocities taken as physTakeVelocities would):
// how much they changed each body, and its impacts' strikes, for physicsJacobiApplyKernel.
kernel void physicsJacobiKickKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                    device const PhysicsBody*   bodies    [[buffer(1)]],
                                    device const PhysicsBody*   statics   [[buffer(3)]],
                                    device const PhysicsPair*   pairs     [[buffer(4)]],
                                    device const PhysicsContact* contacts [[buffer(6)]],
                                    device const uint*          order     [[buffer(9)]],
                                    device const uint*          won       [[buffer(10)]],
                                    device const uint*          colouring [[buffer(23)]],
                                    device const PhysicsTables& tables    [[buffer(28)]],
                                    uint j [[thread_position_in_grid]])
{
    uint n = p.counts.x;
    if (j >= physSolvedCount(colouring)) return;
    uint e = physSolved(colouring, order, won, n, j);
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    bool dynamic = (code & PHYS_STATIC) == 0;
    float h = p.gravity.w;
    PhysicsBody a = physTaken(bodies[i], h), b = physTaken(physPartner(code, bodies, statics), h);
    float3 va = a.velocity.xyz, wa = a.angular.xyz, vb = b.velocity.xyz, wb = b.angular.xyz;
    float struck = 0.0f, hardest = 0.0f;
    float3 at = float3(0.0f), along = float3(0.0f);
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        PhysicsContact contact = contacts[e * PHYS_CONTACTS + c];
        PhysKick kick = physContactKick(contact, a, b, p);
        if (!kick.valid) continue;
        if (contact.lambda.y < -PHYS_IMPACT_SPEED && ((a.info.y | b.info.y) & PHYS_PIECE) != 0 && !physLinked(tables, i, a, code, b)) {
            float3 normal = contact.normal.xyz;
            float impulse = max(dot(kick.impulse, normal), 0.0f);
            if (impulse > 0.0f) {
                float3 point = physPoints(contact, a, b, false).pa;
                struck += impulse;
                at += point * impulse;
                along += normal * impulse;
                if (dynamic) hardest = max(hardest, impulse);
            }
        }
        physKick(a, kick.impulse, kick.ra, kick.twist);
        physKick(b, -kick.impulse, kick.rb, -kick.twist);
    }
    float3 dva = a.velocity.xyz - va, dwa = a.angular.xyz - wa, dvb = b.velocity.xyz - vb, dwb = b.angular.xyz - wb;
    uint flags = (any(dva != 0.0f) || any(dwa != 0.0f) ? PHYS_KICK_A : 0u)
               | (dynamic && (any(dvb != 0.0f) || any(dwb != 0.0f)) ? PHYS_KICK_B : 0u) | (struck > 0.0f ? PHYS_KICK_STRUCK : 0u);
    device float4* slot = tables.kicks + 4 * e;
    slot[0] = float4(dva, as_type<float>(flags));
    slot[1] = float4(dwa, 0.0f);
    slot[2] = float4(dvb, 0.0f);
    slot[3] = float4(dwb, 0.0f);
    if (struck > 0.0f) {
        tables.strikes[2 * e] = float4(at, struck);
        tables.strikes[2 * e + 1] = float4(along, hardest);
    }
}

// The tail's pair j's pushes (physPushFracturePair on copies of both bodies, the welds' too: each weld is one pair's),
// how far they moved and turned each body, and its impacts' strikes, for physicsJacobiApplyKernel (`phase` 0). The
// colours past the wide ones were a few pairs each, one after another in one threadgroup: a heap's hubs (a slab that
// a few dozen pieces touch) made them long.
kernel void physicsJacobiPushKernel(constant PhysicsParams&     p         [[buffer(0)]],
                                    device const PhysicsBody*   bodies    [[buffer(1)]],
                                    device const PhysicsBody*   statics   [[buffer(3)]],
                                    device const PhysicsPair*   pairs     [[buffer(4)]],
                                    device PhysicsContact*      contacts  [[buffer(6)]],
                                    device const uint*          order     [[buffer(9)]],
                                    device const uint*          won       [[buffer(10)]],
                                    device const uint*          colouring [[buffer(23)]],
                                    device const PhysicsTables& tables    [[buffer(28)]],
                                    uint j [[thread_position_in_grid]])
{
    uint n = p.counts.x;
    if (j >= physTailCount(colouring)) return;
    uint e = physTailEntry(colouring, order, won, n, j);
    uint i = e / PHYS_PAIRS, code = pairs[e].partner;
    bool dynamic = (code & PHYS_STATIC) == 0;
    PhysicsBody a0 = bodies[i], b0 = physPartner(code, bodies, statics), a = a0, b = b0;
    float h = p.gravity.w, struck = 0.0f, hardest = 0.0f;
    float3 at = float3(0.0f), along = float3(0.0f);
    for (uint c = 0; c < pairs[e].contacts; ++c) {
        uint ci = e * PHYS_CONTACTS + c;
        PhysicsContact contact = contacts[ci];
        if (contact.lambda.w == 1.0f) {   // a weld (physPushFracturePair)
            uint w = uint(contact.anchorA.x);
            bool torn = physStruck(tables.fracture[i]) || physStruck(tables.fracture[code]);
            physSolveWeld(tables.welds[w], a, b, tables.welds[w].info.x == i, h, p.softDamping.z, tables.loose, torn);
            if (tables.welds[w].info.z == 2) tables.links[PHYS_LINK_NEW] = 1;
            continue;
        }
        PhysPush push = physContactPush(contact, a, b, h);
        contacts[ci].lambda = float4(push.lambda, push.speed, 0.0f, 0.0f);
        if (!(push.lambda > 0.0f)) continue;
        if (((a.info.y | b.info.y) & PHYS_PIECE) != 0 && -push.speed > PHYS_IMPACT_SPEED && !physLinked(tables, i, a, code, b)) {
            float impulse = push.lambda / h;
            float3 point = physPoints(contact, a, b, false).pa;
            struck += impulse;
            at += point * impulse;
            along += contact.normal.xyz * impulse;
            if (dynamic) hardest = max(hardest, impulse);
        }
        physShove(a, push.impulse, push.ra);
        physShove(b, -push.impulse, push.rb);
    }
    float3 dxa = a.position.xyz - a0.position.xyz, dxb = b.position.xyz - b0.position.xyz;
    float3 dta = all(a.rotation == a0.rotation) ? float3(0.0f) : physTurned(a0.rotation, a.rotation);
    float3 dtb = all(b.rotation == b0.rotation) ? float3(0.0f) : physTurned(b0.rotation, b.rotation);
    uint flags = (any(dxa != 0.0f) || any(dta != 0.0f) ? PHYS_KICK_A : 0u)
               | (dynamic && (any(dxb != 0.0f) || any(dtb != 0.0f)) ? PHYS_KICK_B : 0u) | (struck > 0.0f ? PHYS_KICK_STRUCK : 0u);
    device float4* slot = tables.kicks + 4 * e;
    slot[0] = float4(dxa, as_type<float>(flags));
    slot[1] = float4(dta, 0.0f);
    slot[2] = float4(dxb, 0.0f);
    slot[3] = float4(dtb, 0.0f);
    if (struck > 0.0f) {
        tables.strikes[2 * e] = float4(at, struck);
        tables.strikes[2 * e + 1] = float4(along, hardest);
    }
}

// Body i (`phase` 1, the kicks): its velocities taken (physTakeVelocities), then its pairs' kicks, each scaled by how much they all overlap
// it: k_e = |d_e|^2 / max(d_e . S, |d_e|^2), with d the kick as a 6-vector (the velocity's change, the spin's at the
// body's radius) and S their sum. Kicks that agree count as one, kicks across each other each count whole (a body
// against a wall and on a floor), and kicks against each other cancel. A plain mean took a k-th of a support's kick,
// which stops what the push left of a contact's speed apart: the heaps bounced and blew apart; a mean weighted by size
// still left loose heaps awake. Their strikes onto its strain (physStrike: the point the same for both, the normal
// turned for the partner) by the same shares while it moves (each pair asked the whole of it), and a projectile's
// hardest hit on a held piece (physHitHeld). `phase` 0, the tail's pushes: the same with how far they moved and
// turned it, from its pairs in the tail (physInTail) alone.
struct PhysKickPart { float3 v, w; bool kicked; };

inline PhysKickPart physKickPart(device const PhysicsTables& t, uint e, uint i) {
    bool owner = e / PHYS_PAIRS == i;
    device const float4* slot = t.kicks + 4 * e;
    uint flags = as_type<uint>(slot[0].w), side = owner ? 0 : 2;
    PhysKickPart out = {slot[side].xyz, slot[side + 1].xyz, (flags & (owner ? PHYS_KICK_A : PHYS_KICK_B)) != 0};
    return out;
}

// Kick e's share of body i, against the sum of its kicks (sv, sw: the spin's at the radius).
inline float physKickShare(PhysKickPart k, float3 sv, float3 sw, float radius) {
    if (!k.kicked) return 0.0f;
    float3 w = k.w * radius;
    float self = dot(k.v, k.v) + dot(w, w);
    return self > 0.0f ? self / max(dot(k.v, sv) + dot(w, sw), self) : 0.0f;
}

kernel void physicsJacobiApplyKernel(constant PhysicsParams&     p      [[buffer(0)]],
                                     device PhysicsBody*         bodies [[buffer(1)]],
                                     device const PhysicsPair*   pairs  [[buffer(4)]],
                                     constant uint&              phase  [[buffer(12)]],
                                     device const PhysicsTables& tables [[buffer(28)]],
                                     uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    PhysicsBody b = bodies[i];
    bool kicks = phase != 0, any = false;
    bool moves = physMoves(b), piece = (b.info.y & PHYS_PIECE) != 0;
    float radius = b.invInertia.w;
    uint from = tables.touches[i], to = tables.touches[i + 1];
    float3 sv = float3(0.0f), sw = float3(0.0f), dv = float3(0.0f), dw = float3(0.0f);
    for (uint r = from; r < to; ++r) {
        uint e = tables.touchList[r];
        if (!kicks && !physInTail(pairs[e].pad)) continue;
        any = true;
        PhysKickPart k = physKickPart(tables, e, i);
        if (!k.kicked) continue;
        sv += k.v;
        sw += k.w * radius;
    }
    for (uint r = from; moves && any && r < to; ++r) {
        uint e = tables.touchList[r];
        if (!kicks && !physInTail(pairs[e].pad)) continue;
        PhysKickPart k = physKickPart(tables, e, i);
        float share = physKickShare(k, sv, sw, radius);
        dv += k.v * share;
        dw += k.w * share;
    }
    for (uint r = from; any && r < to; ++r) {
        uint e = tables.touchList[r];
        bool owner = e / PHYS_PAIRS == i;
        if (!kicks && !physInTail(pairs[e].pad)) continue;
        if ((as_type<uint>(tables.kicks[4 * e].w) & PHYS_KICK_STRUCK) == 0) continue;
        float share = moves ? physKickShare(physKickPart(tables, e, i), sv, sw, radius) : 1.0f;
        float4 s = tables.strikes[2 * e] * share, d = tables.strikes[2 * e + 1];
        if (piece) {
            device PhysicsFractureState& f = tables.fracture[i];
            f.strain.x += s.w;
            f.impact += float4(s.xyz, s.w);
            f.direction.xyz += (owner ? d.xyz : -d.xyz) * share;
        } else if (d.w * share > 0.0f) {
            uint other = owner ? pairs[e].partner : e / PHYS_PAIRS;
            uint info = bodies[other].info.y;
            bool fixed = (info & PHYS_PIECE) != 0 && bodies[other].position.w == 0.0f;   // (physFixed)
            if (fixed && d.w * share > tables.fracture[i].strain.x) {
                tables.fracture[i].strain.x = d.w * share;
                tables.fracture[i].strain.z = float(other);
            }
        }
    }
    if (!moves || (!kicks && !any)) return;
    if (kicks) {
        b = physTaken(b, p.gravity.w);
        b.velocity = float4(b.velocity.xyz + dv, b.velocity.w);
        b.angular = float4(b.angular.xyz + dw, b.angular.w);
    } else {
        b.position = float4(b.position.xyz + dv, b.position.w);
        b.rotation = physTurn(b.rotation, dw);
    }
    bodies[i] = b;
}

// Joint colour `range` (jointStarts[c], jointStarts[c + 1]: the CPU knows them): solved (`colour` 0), or damped (1).
kernel void physicsWideJointsKernel(constant PhysicsParams&    p      [[buffer(0)]],
                                    device PhysicsBody*        bodies [[buffer(1)]],
                                    constant uint&             colour [[buffer(12)]],
                                    device const PhysicsJoint* joints [[buffer(25)]],
                                    constant uint2&            range  [[buffer(11)]],
                                    uint k [[thread_position_in_grid]])
{
    if (range.x + k >= range.y) return;
    if (colour == 0) physSolveJoint(bodies, joints[range.x + k]);
    else physDampJoint(bodies, joints[range.x + k], p.gravity.w);
}

// MARK: - Drawing

struct PhysicsPoseParams {
    uint bodies;
    uint descriptorStride;   // Metal's tracer: the instance descriptors' stride (their matrix comes first); 0: none
    uint pad0, pad1;
};
static_assert(sizeof(PhysicsPoseParams) == 16, "PhysicsPoseParams: PhysicsGPU.PoseParams");

// A body's instance transform (PhysicsWorld.transform): its shape space in the world.
inline float4x4 physTransform(float3 x, float4 q, PhysicsShape shape) {
    float4 r = quatMul(q, physConj(shape.comRotation));
    float3 c0 = quatRotate(r, float3(1, 0, 0)), c1 = quatRotate(r, float3(0, 1, 0)), c2 = quatRotate(r, float3(0, 0, 1));
    float3 t = x - (c0 * shape.comPosition.x + c1 * shape.comPosition.y + c2 * shape.comPosition.z);
    return float4x4(float4(c0, 0), float4(c1, 0), float4(c2, 0), float4(t, 1));
}

// ...drawn at `scale` about its centre of mass (less than 1 as it fades; a disabled body's PhysicsWorld.hiddenScale).
inline float4x4 physScaledTransform(float3 x, float4 q, PhysicsShape shape, float scale) {
    float4 r = quatMul(q, physConj(shape.comRotation));
    float3 c0 = quatRotate(r, float3(1, 0, 0)) * scale, c1 = quatRotate(r, float3(0, 1, 0)) * scale, c2 = quatRotate(r, float3(0, 0, 1)) * scale;
    float3 t = x - (c0 * shape.comPosition.x + c1 * shape.comPosition.y + c2 * shape.comPosition.z);
    return float4x4(float4(c0, 0), float4(c1, 0), float4(c2, 0), float4(t, 1));
}

// Every body's instance record for this frame (and Metal's descriptor), where the steps put it; last frame's pose is
// its previous transform. The pose also goes to the slot's snapshot, which the CPU reads once the frame is done.
kernel void physicsPoseKernel(constant PhysicsPoseParams&  pp          [[buffer(0)]],
                              device const PhysicsBody*    bodies      [[buffer(1)]],
                              device const PhysicsShape*   shapes      [[buffer(2)]],
                              device float4*               lastPose    [[buffer(3)]],   // per body: position, rotation
                              device float4*               snapshot    [[buffer(4)]],
                              device InstanceData*         instances   [[buffer(5)]],
                              device uchar*                descriptors [[buffer(6)]],
                              uint i [[thread_position_in_grid]])
{
    if (i >= pp.bodies) return;
    PhysicsBody b = bodies[i];
    PhysicsShape shape = shapes[b.info.x];
    float4x4 m = physTransform(b.position.xyz, b.rotation, shape);
    float4x4 previous = physTransform(lastPose[2 * i].xyz, lastPose[2 * i + 1], shape);
    lastPose[2 * i] = float4(b.position.xyz, 0.0f);
    lastPose[2 * i + 1] = b.rotation;
    snapshot[2 * i] = float4(b.position.xyz, 0.0f);
    snapshot[2 * i + 1] = b.rotation;
    // The inverse of a rotation R and a translation t: R^T and -R^T t; the normal matrix is its transpose.
    float3x3 r = float3x3(m[0].xyz, m[1].xyz, m[2].xyz);
    float3x3 rt = transpose(r);
    float3 it = -(rt * m[3].xyz);
    float4x4 inverse = float4x4(float4(rt[0], 0), float4(rt[1], 0), float4(rt[2], 0), float4(it, 1));
    uint instance = b.info.z;
    instances[instance].transform = m;
    instances[instance].prevTransform = previous;
    instances[instance].normalMatrix = transpose(inverse);
    if (pp.descriptorStride != 0) {
        device float* d = (device float*)(descriptors + instance * pp.descriptorStride);
        for (uint c = 0; c < 4; ++c) {
            for (uint row = 0; row < 3; ++row) d[c * 3 + row] = m[c][row];
        }
    }
}

// ...with fractured objects (its own kernel: the plain one stays as it was): a disabled body drawn shrunk to nothing,
// a fading one smaller (PhysicsWorld.drawnScale); the snapshot's w says how far it is hidden (Scene.placeBodies).
kernel void physicsFracturePoseKernel(constant PhysicsPoseParams&       pp          [[buffer(0)]],
                                      device const PhysicsBody*         bodies      [[buffer(1)]],
                                      device const PhysicsShape*        shapes      [[buffer(2)]],
                                      device float4*                    lastPose    [[buffer(3)]],
                                      device float4*                    snapshot    [[buffer(4)]],
                                      device InstanceData*              instances   [[buffer(5)]],
                                      device uchar*                     descriptors [[buffer(6)]],
                                      device const PhysicsFractureState* fracture   [[buffer(7)]],
                                      uint i [[thread_position_in_grid]])
{
    if (i >= pp.bodies) return;
    PhysicsBody b = bodies[i];
    PhysicsShape shape = shapes[b.info.x];
    float scale = (b.info.y & PHYS_DISABLED) != 0 ? 0.0f : fracture[i].direction.w;
    float drawn = max(scale, 1e-4f);
    float4x4 m = physScaledTransform(b.position.xyz, b.rotation, shape, drawn);
    float4x4 previous = physScaledTransform(lastPose[2 * i].xyz, lastPose[2 * i + 1], shape, drawn);
    lastPose[2 * i] = float4(b.position.xyz, 0.0f);
    lastPose[2 * i + 1] = b.rotation;
    snapshot[2 * i] = float4(b.position.xyz, 1.0f - scale);
    snapshot[2 * i + 1] = b.rotation;
    // The inverse of a rotation R x a scale s and a translation t: R^T / s and -R^T t / s.
    float3x3 r = float3x3(m[0].xyz, m[1].xyz, m[2].xyz);
    float3x3 rt = transpose(r) / (drawn * drawn);
    float3 it = -(rt * m[3].xyz);
    float4x4 inverse = float4x4(float4(rt[0], 0), float4(rt[1], 0), float4(rt[2], 0), float4(it, 1));
    uint instance = b.info.z;
    instances[instance].transform = m;
    instances[instance].prevTransform = previous;
    instances[instance].normalMatrix = transpose(inverse);
    if (pp.descriptorStride != 0) {
        device float* d = (device float*)(descriptors + instance * pp.descriptorStride);
        for (uint c = 0; c < 4; ++c) {
            for (uint row = 0; row < 3; ++row) d[c * 3 + row] = m[c][row];
        }
    }
}

// Every particle's instance record for the frame (a translation: a ball has no turn to show), and Metal's descriptor.
kernel void physicsParticlePoseKernel(constant PhysicsPoseParams&    pp          [[buffer(0)]],
                                      device const PhysicsParticle*  particles   [[buffer(1)]],
                                      device float4*                 lastPose    [[buffer(2)]],
                                      device InstanceData*           instances   [[buffer(3)]],
                                      device uchar*                  descriptors [[buffer(4)]],
                                      uint i [[thread_position_in_grid]])
{
    if (i >= pp.bodies) return;   // (here: the particles)
    PhysicsParticle q = particles[i];
    if (q.info.x == PHYS_NONE) return;   // a cloth's vertex: physicsClothMeshKernel draws it
    float3 x = q.position.xyz, before = lastPose[i].xyz;
    lastPose[i] = float4(x, 0.0f);
    uint instance = q.info.x;
    instances[instance].transform = float4x4(float4(1, 0, 0, 0), float4(0, 1, 0, 0), float4(0, 0, 1, 0), float4(x, 1));
    instances[instance].prevTransform = float4x4(float4(1, 0, 0, 0), float4(0, 1, 0, 0), float4(0, 0, 1, 0), float4(before, 1));
    // The inverse's transpose: identity with the negated translation along the bottom row.
    instances[instance].normalMatrix = float4x4(float4(1, 0, 0, -x.x), float4(0, 1, 0, -x.y), float4(0, 0, 1, -x.z), float4(0, 0, 0, 1));
    if (pp.descriptorStride != 0) {
        device float* d = (device float*)(descriptors + instance * pp.descriptorStride);
        d[0] = 1; d[1] = 0; d[2] = 0; d[3] = 0; d[4] = 1; d[5] = 0; d[6] = 0; d[7] = 0; d[8] = 1;
        d[9] = x.x; d[10] = x.y; d[11] = x.z;
    }
}

// Where the world was after a step (PhysicsGPU.encodeKeep): each particle's place, each body's place and turn. A car
// world keeps the two before its latest, for the frames drawn between its steps.
kernel void physicsKeepKernel(constant uint2&               counts    [[buffer(0)]],   // particles, bodies
                              device const PhysicsParticle* particles [[buffer(1)]],
                              device const PhysicsBody*     bodies    [[buffer(2)]],
                              device float4*                keptParticles [[buffer(3)]],
                              device float4*                keptBodies    [[buffer(4)]],
                              uint i [[thread_position_in_grid]])
{
    if (i < counts.x) keptParticles[i] = float4(particles[i].position.xyz, 0.0f);
    if (i < counts.y) {
        keptBodies[2 * i] = float4(bodies[i].position.xyz, 0.0f);
        keptBodies[2 * i + 1] = bodies[i].rotation;
    }
}

// The particles and bodies as a frame between two kept steps draws them (PhysicsGPU.encodeDrawn, as the CPU's
// PhysicsStepper.Drawn.between): placed `t` of the way from the one to the other (`latest`: the other is the world as it
// is), turned as far; everything else the world's as it is.
struct PhysicsDrawnParams {
    uint  particles, bodies;
    float t;
    uint  latest;
};
static_assert(sizeof(PhysicsDrawnParams) == 16, "PhysicsDrawnParams: PhysicsGPU.DrawnParams");

kernel void physicsDrawnKernel(constant PhysicsDrawnParams&  dp            [[buffer(0)]],
                               device const PhysicsParticle* particles     [[buffer(1)]],
                               device const PhysicsBody*     bodies        [[buffer(2)]],
                               device const float4*          fromParticles [[buffer(3)]],
                               device const float4*          fromBodies    [[buffer(4)]],
                               device const float4*          toParticles   [[buffer(5)]],
                               device const float4*          toBodies      [[buffer(6)]],
                               device PhysicsParticle*       drawnParticles [[buffer(7)]],
                               device PhysicsBody*           drawnBodies    [[buffer(8)]],
                               uint i [[thread_position_in_grid]])
{
    if (i < dp.particles) {
        PhysicsParticle q = particles[i];
        float3 to = dp.latest != 0u ? q.position.xyz : toParticles[i].xyz;
        q.position.xyz = mix(fromParticles[i].xyz, to, dp.t);
        drawnParticles[i] = q;
    }
    if (i < dp.bodies) {
        PhysicsBody b = bodies[i];
        float3 to = dp.latest != 0u ? b.position.xyz : toBodies[2 * i].xyz;
        float4 from = fromBodies[2 * i + 1], turn = dp.latest != 0u ? b.rotation : toBodies[2 * i + 1];
        if (dot(from, turn) < 0.0f) turn = -turn;
        b.position.xyz = mix(fromBodies[2 * i].xyz, to, dp.t);
        b.rotation = normalize(mix(from, turn, dp.t));
        drawnBodies[i] = b;
    }
}

// A cloth's mesh (PhysicsWorld.clothTable): its first particle, its grid, its first vertex, and its last frame's
// vertices' offset.
struct PhysicsCloth {
    uint4 grid;       // first particle, columns, rows, first vertex
    uint4 previous;   // x = prevOffset
};

// Every cloth vertex into the scene's vertex buffer, as the crowd's skinning writes its poses: last frame's place
// first (motion vectors), then this frame's, and its normal across its neighbours in the grid (the mesh's winding:
// along a row, then down a column). The refits follow.
kernel void physicsClothMeshKernel(constant uint&                count     [[buffer(0)]],
                                   device const PhysicsParticle* particles [[buffer(1)]],
                                   device const PhysicsCloth*    cloths    [[buffer(2)]],
                                   device float3*                positions [[buffer(3)]],
                                   device float3*                normals   [[buffer(4)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= count) return;
    PhysicsParticle q = particles[i];
    if ((q.info.y & PHYS_CLOTH) == 0) return;
    PhysicsCloth cloth = cloths[q.info.w];
    uint v = i - cloth.grid.x, columns = cloth.grid.y, rows = cloth.grid.z;
    uint c = v % columns, r = v / columns;
    uint first = cloth.grid.x;
    float3 left = particles[first + r * columns + (c > 0 ? c - 1 : c)].position.xyz;
    float3 right = particles[first + r * columns + min(c + 1, columns - 1)].position.xyz;
    float3 up = particles[first + (r > 0 ? r - 1 : r) * columns + c].position.xyz;
    float3 down = particles[first + min(r + 1, rows - 1) * columns + c].position.xyz;
    uint at = q.info.z;
    positions[at + cloth.previous.x] = positions[at];
    positions[at] = q.position.xyz;
    normals[at] = physDirection(cross(down - up, right - left));
}

// Every soft body's drawn vertex into the scene's vertex buffer (PhysicsWorld.drawnSoftVertex): last frame's place
// first (motion vectors), then this frame's, where its tets put it, averaged. The normals follow, then the refits.
// A car's vertex (CarSurface) also takes its damage from the nodes of the triangle it is on (their info.z: crush,
// scrape, dirt, a byte each: CarDamage.swift) into `damage`, at its place, for the paint (Surface.metal carDamage);
// on a broken pane (its bit in its car's first nodes' info.z, from bit 24) it folds away to its car's first node, on
// a broken lamp it is dark (w).
kernel void physicsSoftMeshKernel(constant uint2&                 range     [[buffer(0)]],   // first vertex, count
                                  device const PhysicsParticle*   particles [[buffer(1)]],
                                  device const PhysicsSoftVertex* vertices  [[buffer(2)]],
                                  device float3*                  positions [[buffer(3)]],
                                  device const PhysicsSoftEmbed*  embeds    [[buffer(4)]],
                                  device const PhysicsBody*       bodies    [[buffer(5)]],
                                  device uchar4*                  damage    [[buffer(6)]],
                                  uint t [[thread_position_in_grid]])
{
    if (t >= range.y) return;
    PhysicsSoftVertex s = vertices[range.x + t];
    float3 p = float3(0.0f);
    for (uint k = s.embeds.x, end = k + s.embeds.y; k < end; ++k) {
        PhysicsSoftEmbed e = embeds[k];
        if (e.ids.w == PHYS_EMBED_BODY) {   // on a body: a head, a hand, a foot
            PhysicsBody b = bodies[e.ids.x];
            p += (b.position.xyz + quatRotate(b.rotation, e.bary.xyz)) * e.bary.w;
            continue;
        }
        if (e.ids.w == PHYS_EMBED_TRIANGLE) {   // on a skin's triangle, out along its normal
            float3 a = particles[e.ids.x].position.xyz, u = particles[e.ids.y].position.xyz - a, v = particles[e.ids.z].position.xyz - a;
            p += (a + u * e.bary.x + v * e.bary.y + physDirection(cross(u, v)) * e.bary.z) * e.bary.w;
            continue;
        }
        float3 x0 = particles[e.ids.x].position.xyz;
        float3 e1 = particles[e.ids.y].position.xyz - x0, e2 = particles[e.ids.z].position.xyz - x0, e3 = particles[e.ids.w].position.xyz - x0;
        p += (x0 + e1 * e.bary.x + e2 * e.bary.y + e3 * e.bary.z) * e.bary.w;
    }
    uint at = s.info.x;
    if ((s.embeds.z & PHYS_CAR_VERTEX) != 0u) {
        PhysicsSoftEmbed e = embeds[s.embeds.x];
        float3 w = float3(1.0f - e.bary.x - e.bary.y, e.bary.xy);
        uint3 z = uint3(particles[e.ids.x].info.z, particles[e.ids.y].info.z, particles[e.ids.z].info.z);
        float3 d = float3(z.x & 0xFFu, (z.x >> 8) & 0xFFu, (z.x >> 16) & 0xFFu) * w.x
                 + float3(z.y & 0xFFu, (z.y >> 8) & 0xFFu, (z.y >> 16) & 0xFFu) * w.y
                 + float3(z.z & 0xFFu, (z.z >> 8) & 0xFFu, (z.z >> 16) & 0xFFu) * w.z;
        uint pane = s.embeds.z & 0xFFu;
        bool broken = pane != 0u && ((particles[s.embeds.w + (pane - 1u) / 8u].info.z >> (24u + (pane - 1u) % 8u)) & 1u) != 0u;
        bool lamp = (s.embeds.z & PHYS_CAR_LAMP) != 0u;
        if (broken && !lamp) p = particles[s.embeds.w].position.xyz;
        damage[at] = uchar4(uint4(uint3(clamp(d + 0.5f, 0.0f, 255.0f)), broken && lamp ? 255u : 0u));
    }
    positions[at + s.info.y] = positions[at];
    positions[at] = p;
}

// ...and each one's normal across the triangles around it (PhysicsWorld.drawnSoftNormal).
kernel void physicsSoftNormalsKernel(constant uint2&                 range     [[buffer(0)]],   // first vertex, count
                                     device const PhysicsSoftVertex* vertices  [[buffer(1)]],
                                     device const uint2*             rings     [[buffer(2)]],
                                     device const float3*            positions [[buffer(3)]],
                                     device float3*                  normals   [[buffer(4)]],
                                     uint t [[thread_position_in_grid]])
{
    if (t >= range.y) return;
    PhysicsSoftVertex s = vertices[range.x + t];
    float3 p = positions[s.info.x], n = float3(0.0f);
    for (uint k = s.info.w >> 5, end = k + (s.info.w & 31u); k < end; ++k) {
        n += cross(positions[rings[k].x] - p, positions[rings[k].y] - p);
    }
    normals[s.info.x] = length_squared(n) > 1e-20f ? normalize(n) : float3(0, 1, 0);
}

// MARK: - Hair (PhysicsHair.swift)

struct PhysicsStrand {
    uint4  info;        // x = body (PHYS_NONE: the world's), y = first vertex, z = vertices, w = 1: still on a sleeping body
    float4 stiffness;   // global at the root, at the tip, local, DFTL damping
    float4 across;      // body space; w = length
    float4 pad;
};
static_assert(sizeof(PhysicsStrand) == 64, "PhysicsStrand: GPUHairStrand");

struct PhysicsHairVertex {
    float4 position;    // w = radius
    float4 previous;    // w = rest length of the segment before it
    float4 velocity;    // w = friction
    float4 rest;        // root body's space; w = global stiffness
};
static_assert(sizeof(PhysicsHairVertex) == 64, "PhysicsHairVertex: GPUHairVertex");

struct PhysicsHairParams {
    float4 gravity;     // w = substep
    float4 wind;        // xyz = velocity, w = gustiness
    uint4  counts;      // strands, bodies, statics, substeps
    float4 air;         // drag, rest speed, (the CPU's step time: the GPU keeps its own clock), 0
};
static_assert(sizeof(PhysicsHairParams) == 64, "PhysicsHairParams: GPUHairParams");

struct PhysicsHairGroup {
    uint4  counts;      // first guide, guides, drawn per guide, a guide's vertices
    uint4  mesh;        // first control point, last frame's offset, seed
    float4 shape;       // spread, clumping, curl
    float4 pad;
};
static_assert(sizeof(PhysicsHairGroup) == 64, "PhysicsHairGroup: GPUHairGroup");

constant uint PHYS_HAIR_VERTICES = 16, PHYS_HAIR_COLLIDERS = 8;   // PhysicsWorld.maxHairVertices, maxHairColliders
constant float PHYS_HAIR_PUSH = 0.01f, PHYS_HAIR_REACH = 0.15f;  // PhysicsWorld.hairPush, hairReach

// PhysicsWorld.breeze, transport, between.
inline float3 physBreeze(float4 wind, float3 x, float t) {
    float along = dot(x, float3(0.7f, 0.2f, 0.5f));
    float gust = 1.0f + wind.w * (0.6f * sin(1.1f * t - 1.7f * along) + 0.4f * sin(2.9f * t + 2.3f * x.y));
    return wind.xyz * gust;
}
inline float3 physTransport(float3 a, float3 b, float3 v) {
    float c = dot(a, b);
    if (!(c > -0.999f)) return v;
    float3 k = cross(a, b);
    return v * c + cross(k, v) + k * (dot(k, v) / (1.0f + c));
}

// PhysicsWorld.pushOut.
inline float3 physHairPushOut(PhysicsShapes w, float3 y, PhysicsHairVertex hv, thread const uint* colliders, uint count,
                              device const PhysicsBody* bodies, device const PhysicsBody* statics, float h) {
    for (uint c = 0; c < count; ++c) {
        PhysicsBody b = physPartner(colliders[c], bodies, statics);
        PhysPose pose = physPose(b);
        uint shape = b.info.x;
        float3 local = pose.toBody(y);
        float depth = physDistance(w, shape, local) - hv.position.w;
        if (!(depth < 0.0f)) continue;
        float3 normal = pose.direction(physGradient(w, shape, local));
        float3 surface = b.velocity.xyz + cross(b.angular.xyz, y - pose.position);
        y += physParticlePush(normal, min(-depth, PHYS_HAIR_PUSH), y - hv.previous.xyz - surface * h, sqrt(hv.velocity.w * b.velocity.w));
    }
    return y;
}

// PhysicsWorld.stepStrand: a step of strand i, after the bodies' (`start`: their poses when it began), at the clock's
// time; its vertices one after another.
kernel void physicsHairKernel(constant PhysicsParams&       p          [[buffer(0)]],
                              constant PhysicsHairParams&   hp         [[buffer(1)]],
                              device PhysicsStrand*         strands    [[buffer(2)]],
                              device PhysicsHairVertex*     v          [[buffer(3)]],
                              device const PhysicsBody*     bodies     [[buffer(4)]],
                              device const float4*          start      [[buffer(5)]],
                              device const PhysicsBody*     statics    [[buffer(6)]],
                              device const float4*          bounds     [[buffer(7)]],
                              device const PhysicsShape*    shapes     [[buffer(8)]],
                              device const float4*          samples    [[buffer(9)]],
                              device const SDFScene&        sdf        [[buffer(10)]],
                              device const float*           clock      [[buffer(11)]],
                              uint s [[thread_position_in_grid]])
{
    if (s >= hp.counts.x) return;
    PhysicsShapes w = {shapes, samples, sdf};
    PhysicsStrand strand = strands[s];
    uint first = strand.info.y, n = strand.info.z, body = strand.info.x;
    bool asleep = body != PHYS_NONE && (bodies[body].info.y & PHYS_ASLEEP) != 0;
    if (asleep && strand.info.w != 0) return;
    float3 p0 = float3(0.0f), p1 = float3(0.0f);
    float4 q0 = float4(0, 0, 0, 1), q1 = q0;
    if (body != PHYS_NONE) {
        p0 = start[2 * body].xyz;
        q0 = start[2 * body + 1];
        p1 = bodies[body].position.xyz;
        q1 = bodies[body].rotation;
    }
    // The colliders near it (PhysicsWorld.hairColliders): statics, then bodies, the first PHYS_HAIR_COLLIDERS.
    PhysPose end;
    end.position = p1;
    end.rotation = q1;
    float3 centre = end.toWorld(v[first].rest.xyz);
    float reach = strand.across.w + PHYS_HAIR_REACH;
    uint colliders[PHYS_HAIR_COLLIDERS];
    uint count = 0;
    for (uint k = 0; k < hp.counts.z && count < PHYS_HAIR_COLLIDERS; ++k) {
        PhysicsBody st = statics[k];
        bool touches;
        if (shapes[st.info.x].info.x == PHYS_PLANE) {
            touches = dot(centre - st.position.xyz, quatRotate(st.rotation, float3(0, 1, 0))) < reach;
        } else {
            float3 nearest = clamp(centre, bounds[2 * k].xyz, bounds[2 * k + 1].xyz);
            touches = length_squared(centre - nearest) < reach * reach;
        }
        if (touches) colliders[count++] = k | PHYS_STATIC;
    }
    for (uint j = 0; j < hp.counts.y && count < PHYS_HAIR_COLLIDERS; ++j) {
        if ((bodies[j].info.y & PHYS_DISABLED) != 0) continue;
        float r = reach + physReach(bodies[j], p);
        if (length_squared(bodies[j].position.xyz - centre) < r * r) colliders[count++] = j;
    }
    float h = hp.gravity.w;
    uint subs = hp.counts.w;
    float air = min(hp.air.x * h, 1.0f);
    float3 corrections[PHYS_HAIR_VERTICES + 1], before[PHYS_HAIR_VERTICES];
    for (uint i = 0; i < n; ++i) before[i] = v[first + i].position.xyz;
    for (uint sub = 0; sub < subs; ++sub) {
        PhysPose pose = physBetween(p0, q0, p1, q1, float(sub + 1) / float(subs));
        float t = clock[0] + h * float(sub + 1);
        float3 root = pose.toWorld(v[first].rest.xyz);
        v[first].previous = float4(v[first].position.xyz, v[first].previous.w);
        v[first].position = float4(root, v[first].position.w);
        for (uint i = first + 1; i < first + n; ++i) {
            float3 x = v[i].position.xyz;
            float3 vel = v[i].velocity.xyz;
            vel += (physBreeze(hp.wind, x, t) - vel) * air + hp.gravity.xyz * h;
            v[i].previous = float4(x, v[i].previous.w);
            float3 y = x + vel * h;
            y += (pose.toWorld(v[i].rest.xyz) - y) * v[i].rest.w;
            v[i].position = float4(y, v[i].position.w);
        }
        float3 restBefore = float3(0.0f);
        for (uint i = first + 1; i < first + n; ++i) {
            float3 a = v[i - 1].position.xyz, x = v[i].position.xyz;
            float3 restDir = physDirection(pose.direction(v[i].rest.xyz - v[i - 1].rest.xyz));
            float3 want = i == first + 1 ? restDir : physTransport(restBefore, physDirection(a - v[i - 2].position.xyz), restDir);
            float3 d = (want * length(x - a) - (x - a)) * strand.stiffness.z;
            if (i == first + 1) {
                v[i].position = float4(x + d, v[i].position.w);
            } else {
                v[i].position = float4(x + 0.5f * d, v[i].position.w);
                v[i - 1].position = float4(a - 0.5f * d, v[i - 1].position.w);
            }
            restBefore = restDir;
        }
        for (uint i = first + 1; i < first + n; ++i) {
            float3 a = v[i - 1].position.xyz, x = v[i].position.xyz;
            float3 led = a + physDirection(x - a) * v[i].previous.w;
            corrections[i - first] = led - x;
            float3 y = physHairPushOut(w, led, v[i], colliders, count, bodies, statics, h);
            y = a + physDirection(y - a) * v[i].previous.w;
            v[i].position = float4(y, v[i].position.w);
        }
        corrections[n] = float3(0.0f);
        for (uint i = first + 1; i < first + n; ++i) {
            float3 moved = v[i].position.xyz - v[i].previous.xyz;
            v[i].velocity = float4((moved - strand.stiffness.w * corrections[i - first + 1]) / h, v[i].velocity.w);
        }
        v[first].velocity = float4((root - v[first].previous.xyz) / h, v[first].velocity.w);
    }
    uint still = 0;
    if (asleep) {
        still = 1;
        for (uint i = 0; i < n; ++i) if (!(length(v[first + i].position.xyz - before[i]) < hp.air.y * h * float(subs))) still = 0;
    }
    strands[s].info.w = still;
}

// The hair's clock: a step on (after the step's hair).
kernel void physicsHairTickKernel(constant PhysicsHairParams& hp [[buffer(0)]], device float* clock [[buffer(1)]]) {
    clock[0] += hp.gravity.w * float(hp.counts.w);
}

// Back to the start: the vertices, the strands' stillness, the clock.
kernel void physicsHairResetKernel(constant PhysicsHairParams&     hp       [[buffer(0)]],
                                   device const PhysicsHairVertex* initial  [[buffer(1)]],
                                   device PhysicsHairVertex*       vertices [[buffer(2)]],
                                   device PhysicsStrand*           strands  [[buffer(3)]],
                                   device float*                   clock    [[buffer(4)]],
                                   constant uint&                  count    [[buffer(5)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i < count) vertices[i] = initial[i];
    if (i < hp.counts.x) strands[i].info.w = 0;
    if (i == 0) clock[0] = 0.0f;
}

// PhysicsWorld.drawnStrand: drawn strand r of a group, into the scene's vertex buffer (last frame's first, as the cloth's
// vertices are), ahead of the refits.
kernel void physicsHairCurvesKernel(constant PhysicsHairGroup&      g         [[buffer(0)]],
                                    device const PhysicsStrand*     strands   [[buffer(1)]],
                                    device const PhysicsHairVertex* v         [[buffer(2)]],
                                    device const PhysicsBody*       bodies    [[buffer(3)]],
                                    device float3*                  positions [[buffer(4)]],
                                    uint r [[thread_position_in_grid]])
{
    uint perGuide = g.counts.z, n = g.counts.w;
    if (r >= g.counts.y * perGuide) return;
    PhysicsStrand strand = strands[g.counts.x + r / perGuide];
    uint first = strand.info.y;
    float4 rotation = strand.info.x == PHYS_NONE ? float4(0, 0, 0, 1) : bodies[strand.info.x].rotation;
    uint k = r % perGuide;
    uint h0 = pcgHash(g.mesh.z ^ pcgHash(r)), h1 = pcgHash(h0);
    float radius = k == 0 ? 0.0f : g.shape.x * sqrt(float(h0 & 0xFFFFu)) / 256.0f;
    float angle = float(h1 & 0xFFFFu) * (2.0f * M_PI_F / 65536.0f);
    float3 t = physDirection(v[first + 1].position.xyz - v[first].position.xyz);
    float3 b1 = quatRotate(rotation, strand.across.xyz);
    b1 = physDirection(b1 - t * dot(b1, t));
    uint base = g.mesh.x + r * (n + 2);
    float3 before = float3(0.0f), second = float3(0.0f), last = float3(0.0f);
    for (uint i = 0; i < n; ++i) {
        float3 x = v[first + i].position.xyz;
        if (i > 0) {
            float3 next = physDirection(v[first + min(i + 1, n - 1)].position.xyz - v[first + (i + 1 < n ? i : i - 1)].position.xyz);
            b1 = physTransport(t, next, b1);
            t = next;
        }
        float3 b2 = cross(t, b1);
        float f = float(i) / float(n - 1);
        float phase = angle + f * 12.566f;
        float offset = radius * (1.0f - g.shape.y * f);
        float curl = g.shape.z * f;
        float3 point = x + (b1 * cos(angle) + b2 * sin(angle)) * offset + (b1 * cos(phase) + b2 * sin(phase)) * curl;
        positions[base + 1 + i + g.mesh.y] = positions[base + 1 + i];
        positions[base + 1 + i] = point;
        if (i == 0) before = point;
        if (i == 1) second = point;
        if (i == n - 2) last = point;
        if (i == n - 1) {
            positions[base + n + 1 + g.mesh.y] = positions[base + n + 1];
            positions[base + n + 1] = 2.0f * point - last;
        }
    }
    positions[base + g.mesh.y] = positions[base];
    positions[base] = 2.0f * before - second;
}

// MARK: - Fracture (Physics+Fracture.swift)

// Back to the start: every body's fracture state, the welds whole again, the clock at 0 (its command count stays).
kernel void physicsFractureResetKernel(constant PhysicsFractureParams&     fp       [[buffer(1)]],
                                       device PhysicsFractureState*        state    [[buffer(2)]],
                                       device PhysicsFractureWeld*         welds    [[buffer(3)]],
                                       device const PhysicsFractureWeld*   initial  [[buffer(4)]],
                                       device uint4*                       clock    [[buffer(5)]],
                                       device float4*                      sleep    [[buffer(6)]],
                                       uint i [[thread_position_in_grid]])
{
    if (i < fp.counts.x) {
        sleep[4 * i + 2] = float4(0.0f);   // (no motion before the first step: PhysicsWorld.reset)
        PhysicsFractureState s;
        s.strain = float4(0.0f);
        s.impact = float4(0.0f);
        s.direction = float4(0, 0, 0, 1);
        s.hold = float4(0.0f);
        state[i] = s;
    }
    if (i < fp.counts.y) welds[i] = initial[i];
    if (i == 0) clock[0].x = 0;
}

// PhysicsWorld.launch.
inline void physLaunch(thread PhysicsBody& b, PhysicsFractureCommand c) {
    b.info.y &= ~(PHYS_DISABLED | PHYS_ASLEEP);
    b.position = float4(c.origin.xyz, b.position.w);
    b.prevPosition = float4(c.origin.xyz, 0.0f);
    b.prevRotation = b.rotation;
    b.velocity = float4(c.direction.xyz * c.direction.w, b.velocity.w);
    b.angular = float4(0.0f, 0.0f, 0.0f, b.angular.w);
}

// PhysicsWorld.free.
inline void physFree(thread PhysicsBody& b, PhysicsFractureNode node) {
    if (b.position.w == 0.0f && node.extra.x > 0.0f) b.position.w = node.extra.x;
    b.info.y &= ~PHYS_ASLEEP;
    b.prevPosition.w = 0.0f;
}

// PhysicsWorld.blast.
inline void physBlast(thread PhysicsBody& b, thread PhysicsFractureState& s, PhysicsFractureNode node, PhysicsFractureCommand c) {
    if ((b.info.y & (PHYS_DISABLED | PHYS_KINEMATIC)) != 0) return;
    float3 o = c.origin.xyz, away = b.position.xyz - o;
    float radius = c.origin.w, d = length(away);
    if (!(d < radius + b.invInertia.w * 0.5f)) return;
    float f = max(1.0f - max(d - b.invInertia.w * 0.5f, 0.0f) / radius, 0.0f);
    float3 dir = physDirection(away / max(d, 1e-4f) + float3(0, 0.35f, 0));
    float dv = c.direction.w * f / float(c.info.w);
    float invMass = b.position.w > 0.0f ? b.position.w : node.extra.x;
    if (!(invMass > 0.0f) || !(dv > 0.0f)) return;
    if (b.position.w > 0.0f) {
        b.info.y &= ~PHYS_ASLEEP;
        b.prevPosition.w = 0.0f;
        b.velocity = float4(b.velocity.xyz + dir * dv, b.velocity.w);
    }
    float impulse = dv / invMass;
    s.strain.x += impulse;
    s.impact += float4(o * impulse, impulse);
    s.direction.xyz += dir * impulse;
}

// The step's commands (PhysicsWorld.beginFractureStep), a thread a body, before the broad phase: the clock is the
// step's index (the CPU's stepIndex), the command count the CPU's.
kernel void physicsFractureCommandKernel(constant PhysicsFractureParams&      fp       [[buffer(1)]],
                                         device PhysicsBody*                  bodies   [[buffer(2)]],
                                         device const PhysicsFractureNode*    nodes    [[buffer(3)]],
                                         device PhysicsFractureState*         state    [[buffer(4)]],
                                         device const PhysicsFractureCommand* commands [[buffer(5)]],
                                         device const uint4*                  clock    [[buffer(6)]],
                                         device float4*                       lastPose [[buffer(7)]],
                                         uint i [[thread_position_in_grid]])
{
    if (i >= fp.counts.x) return;
    uint now = clock[0].x, count = min(clock[0].y, fp.counts.z);
    PhysicsBody b = bodies[i];
    PhysicsFractureState s = state[i];
    bool changed = false;
    for (uint k = 0; k < count; ++k) {
        PhysicsFractureCommand c = commands[k];
        if (!(c.info.x <= now && now < c.info.x + c.info.w)) continue;
        switch (c.info.y) {
        case PHYS_SHOOT:
            if (c.info.z != i || now != c.info.x) break;
            physLaunch(b, c);
            lastPose[2 * i] = float4(b.position.xyz, 0.0f);   // (no streak from where it waited)
            changed = true;
            break;
        case PHYS_BLAST:
            physBlast(b, s, nodes[i], c);
            changed = true;
            break;
        case PHYS_WAKE:
            if (c.info.z != i) break;
            b.info.y &= ~PHYS_ASLEEP;
            b.prevPosition.w = 0.0f;
            changed = true;
            break;
        case PHYS_RELEASE:
            if (c.info.z != i) break;
            physFree(b, nodes[i]);
            changed = true;
            break;
        default: break;
        }
    }
    if ((b.info.y & PHYS_PIECE) == 0) {   // PhysicsWorld.startProjectile: its speed at the step's start, no hit yet
        s.strain = float4(0.0f);
        s.impact = float4(b.velocity.xyz, 0.0f);
        state[i] = s;
    }
    if (!changed) return;
    bodies[i] = b;
    state[i] = s;
}

// A stepper world's commands (PhysicsWorld.runCommands with no fractured objects: shots, blasts' pushes, wakes), a
// thread a body, before the broad phase. `now`: the step's index since the reset (the fracture clock's count).
kernel void physicsCommandKernel(constant PhysicsParams&              p        [[buffer(0)]],
                                 device PhysicsBody*                  bodies   [[buffer(2)]],
                                 device const PhysicsFractureCommand* commands [[buffer(5)]],
                                 device const uint4*                  clock    [[buffer(6)]],   // (y: how many commands)
                                 device float4*                       lastPose [[buffer(7)]],
                                 constant uint&                       now      [[buffer(8)]],
                                 uint i [[thread_position_in_grid]])
{
    if (i >= p.counts.x) return;
    PhysicsBody b = bodies[i];
    PhysicsFractureState unused = {};
    PhysicsFractureNode none = {};
    bool changed = false;
    for (uint k = 0, count = clock[0].y; k < count; ++k) {
        PhysicsFractureCommand c = commands[k];
        if (!(c.info.x <= now && now < c.info.x + c.info.w)) continue;
        if (c.info.y == PHYS_SHOOT && c.info.z == i && now == c.info.x) {
            physLaunch(b, c);
            lastPose[2 * i] = float4(b.position.xyz, 0.0f);
            changed = true;
        } else if (c.info.y == PHYS_BLAST) {
            physBlast(b, unused, none, c);
            changed = true;
        } else if (c.info.y == PHYS_WAKE && c.info.z == i) {
            b.info.y &= ~PHYS_ASLEEP;
            b.prevPosition.w = 0.0f;
            changed = true;
        }
    }
    if (changed) bodies[i] = b;
}

// Phase A of the step's end (PhysicsWorld.verdict): what the step's impacts make of each piece.
kernel void physicsFractureVerdictKernel(constant PhysicsFractureParams&   fp     [[buffer(1)]],
                                         device const PhysicsBody*         bodies [[buffer(2)]],
                                         device const PhysicsFractureNode* nodes  [[buffer(3)]],
                                         device PhysicsFractureState*      state  [[buffer(4)]],
                                         uint i [[thread_position_in_grid]])
{
    if (i >= fp.counts.x) return;
    PhysicsBody b = bodies[i];
    PhysicsFractureNode node = nodes[i];
    PhysicsFractureState s = state[i];
    s.strain.w = 0.0f;
    if ((b.info.y & (PHYS_PIECE | PHYS_DISABLED)) == PHYS_PIECE) {
        float total = s.strain.x + s.strain.z;
        if (node.info.z > 0 && total > node.offset.w) s.strain.w = 1.0f;
        else if (total > node.extra.y && node.info.x != PHYS_NONE) s.strain.w = 2.0f;
        s.strain.y = node.extra.z > 0.0f && (b.info.y & PHYS_ASLEEP) != 0 ? s.strain.y + PHYS_STEP : 0.0f;
    }
    state[i] = s;
}

// Phase B (PhysicsWorld.apply): each body reads only its parent's state and pose (which no thread writes here: a
// breaking parent only sets its flags) and writes only its own, but for the welds a freed piece breaks (each to 1).
kernel void physicsFractureApplyKernel(constant PhysicsFractureParams&   fp         [[buffer(1)]],
                                       device PhysicsBody*               bodies     [[buffer(2)]],
                                       device const PhysicsFractureNode* nodes      [[buffer(3)]],
                                       device PhysicsFractureState*      state      [[buffer(4)]],
                                       device PhysicsFractureWeld*       welds      [[buffer(5)]],
                                       device const uint*                weldStarts [[buffer(6)]],
                                       device const uint2*               weldList   [[buffer(7)]],
                                       device uint4*                     clock      [[buffer(8)]],
                                       device float4*                    lastPose   [[buffer(9)]],
                                       device uint*                      broke      [[buffer(10)]],   // per body: 1 if it broke
                                       uint i [[thread_position_in_grid]])
{
    if (i == 0) clock[0].x += 1;   // (the next step's command kernel reads it)
    if (i >= fp.counts.x) return;
    PhysicsBody b = bodies[i];
    broke[i] = (b.info.y & (PHYS_PIECE | PHYS_DISABLED)) == PHYS_PIECE && state[i].strain.w == 1.0f ? 1u : 0u;
    if ((b.info.y & PHYS_PIECE) == 0) {
        // PhysicsWorld.giveWay: a projectile whose hardest hit was on a held piece that broke or came free goes on at
        // its speed from the step's start. (The piece's verdict is read while its thread writes it back unchanged.)
        PhysicsFractureState s = state[i];
        if (s.strain.x > 0.0f && state[uint(s.strain.z)].strain.w != 0.0f) bodies[i].velocity.xyz = s.impact.xyz;
        return;
    }
    PhysicsFractureNode node = nodes[i];
    PhysicsFractureState s = state[i];
    float4 tuning = fp.tuning;
    bool freed = false;
    if ((b.info.y & PHYS_DISABLED) == 0) {
        float verdict = s.strain.w;
        if (verdict == 1.0f) {
            bodies[i].info.y = b.info.y | PHYS_DISABLED;   // (its strain stays: its children read it)
            return;
        }
        if (verdict == 2.0f) { physFree(b, node); freed = true; s.hold.x = 0.0f; }
        if (s.hold.x > 0.0f) {   // PhysicsWorld.holdAfterBreak: let go
            s.hold.x -= PHYS_STEP;
            if (!(s.hold.x > 0.0f)) { physFree(b, node); s.hold.x = 0.0f; }
        }
        // Shaken for a while by the step's impacts (LooseJoints.shaken: a weld of it that gives way then breaks).
        float shaken = fp.shaken.x;
        if (shaken > 0.0f) s.hold.y = s.strain.x + s.strain.z > 0.0f ? shaken : max(s.hold.y - PHYS_STEP, 0.0f);
        float scale = min(max(1.0f - (s.strain.y - tuning.x) / max(tuning.y, 1e-3f), 0.0f), 1.0f);
        if (!(scale > 0.0f)) b.info.y |= PHYS_DISABLED;
        s.strain.x = 0.0f;
        s.strain.z = 0.0f;
        s.impact = float4(0.0f);
        s.direction = float4(0, 0, 0, scale);
    } else {
        // Disabled: in its parent's place, if that just broke.
        uint p = node.info.x;
        if (p == PHYS_NONE || state[p].strain.w != 1.0f) return;
        PhysicsFractureState ps = state[p];
        float4 pq = bodies[p].rotation, pv = bodies[p].velocity, pw = bodies[p].angular;
        float4 px = bodies[p].position;
        float3 x = px.xyz + quatRotate(pq, node.offset.xyz);
        float4 q = physNormalize(quatMul(pq, node.rotation));
        float3 v = pv.xyz + cross(pw.xyz, x - px.xyz);
        float total = ps.strain.x + ps.strain.z;
        float3 hit = ps.impact.w > 0.0f ? ps.impact.xyz / ps.impact.w : px.xyz;
        float spread = max(tuning.z * pow(total / max(nodes[p].offset.w, 1e-6f), 1.0f / 3.0f), 1e-3f);
        float f = max(1.0f - max(length(x - hit) - 0.6f * b.invInertia.w, 0.0f) / spread, 0.0f);
        float inherited = total * f * f;
        freed = inherited > node.extra.y;
        bool anchored = (node.info.w & 1u) != 0;
        bool held = px.w == 0.0f && (anchored || !freed);
        b.position = float4(x, held ? 0.0f : node.extra.x);
        b.rotation = q;
        b.prevPosition = float4(x, 0.0f);
        b.prevRotation = q;
        b.info.y &= ~(PHYS_DISABLED | PHYS_ASLEEP);
        s.strain = float4(0, 0, inherited, 0);
        s.impact = float4(0.0f);
        s.direction = float4(0, 0, 0, 1);
        s.hold = float4(held && !anchored ? PHYS_HOLD_AFTER_BREAK : 0.0f, inherited > 0.0f ? fp.shaken.x : 0.0f, 0.0f, 0.0f);
        if (freed && !held) {
            float3 d = ps.direction.xyz;
            float l = length(d);
            if (l > 1e-6f && node.extra.x > 0.0f) v += d / l * min(inherited * tuning.w * node.extra.x, PHYS_FREED_PUSH);
        }
        b.velocity = float4(v, b.velocity.w);
        b.angular = float4(pw.xyz, b.angular.w);
        lastPose[2 * i] = float4(x, 0.0f);   // (no streak from where it waited)
        lastPose[2 * i + 1] = q;
    }
    bodies[i] = b;
    state[i] = s;
    if (freed) {   // (its welds broken, loose ones too: PhysicsWorld.breakWelds)
        for (uint k = weldStarts[i], end = weldStarts[i + 1]; k < end; ++k) {
            device uint* words = (device uint*)(welds + weldList[k].y);   // (info.z: its 15th word)
            uint was = atomic_exchange_explicit((device atomic_uint*)(words + 14), 1u, memory_order_relaxed);
            if (was == 2) words[18] = as_type<uint>(4.0f);   // (loose.z: why it let go, PhysicsWorld.looseLink's whys)
        }
    }
}

// The step's loose links (PhysicsWorld.gatherLooseLinks, colourLooseLinks), by one threadgroup after the commands:
// each thread a run of welds, its loose ones a step older (let go if a piece broke into its children or their time is
// up, their pieces woken), the rest in weld order (their counts summed in order); then by one thread their colours,
// each the lowest neither piece has a link in yet (`masks`, cleared again after), and the links in their colours.
kernel void physicsLooseGatherKernel(constant PhysicsFractureParams& fp     [[buffer(1)]],
                                     device PhysicsBody*             bodies [[buffer(2)]],
                                     device const PhysicsTables&     tables [[buffer(3)]],
                                     uint t [[thread_index_in_threadgroup]],
                                     uint width [[threads_per_threadgroup]])
{
    threadgroup uint before[1024], at[PHYS_LINK_COLOURS + 1];
    device PhysicsFractureWeld* welds = tables.welds;
    device uint* links = tables.links;
    device ulong* masks = tables.masks;
    uint nw = fp.counts.y, per = (nw + width - 1) / width, a = min(t * per, nw), b = min(a + per, nw);
    device uint* order = links + PHYS_LINK_HEAD;
    device uint* kept = order + nw;
    device uint* colours = kept + nw;
    // (No links last step and none since: nothing to scan. The welds are most of a step's start otherwise.)
    bool none = links[PHYS_LINK_COLOURS + 3] == 0 && links[PHYS_LINK_NEW] == 0;
    threadgroup_barrier(mem_flags::mem_device);
    if (none) return;
    if (t == 0) links[PHYS_LINK_NEW] = 0;
    uint mine = 0;
    for (uint w = a; w < b; ++w) {
        if (welds[w].info.z != 2) continue;
        uint x = welds[w].info.x, y = welds[w].info.y;
        float left = welds[w].loose.y - PHYS_STEP;
        welds[w].loose.y = left;
        float why = ((bodies[x].info.y | bodies[y].info.y) & PHYS_DISABLED) != 0 ? 5.0f : left <= 0.0f ? 6.0f : 0.0f;
        if (why == 0.0f) { ++mine; continue; }
        welds[w].info.z = 1;
        welds[w].loose.z = why;
        // (Woken: two threads may wake one piece, each clearing the same flag; nothing else here writes its flags.)
        if ((bodies[x].info.y & PHYS_DISABLED) == 0) { bodies[x].info.y &= ~PHYS_ASLEEP; bodies[x].prevPosition.w = 0.0f; }
        if ((bodies[y].info.y & PHYS_DISABLED) == 0) { bodies[y].info.y &= ~PHYS_ASLEEP; bodies[y].prevPosition.w = 0.0f; }
    }
    before[t] = mine;
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
    if (t == 0) {
        uint sum = 0;
        for (uint k = 0; k < width; ++k) { uint c = before[k]; before[k] = sum; sum += c; }
        links[PHYS_LINK_COLOURS + 3] = sum;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint into = before[t];
    for (uint w = a; w < b; ++w) if (welds[w].info.z == 2) kept[into++] = w;
    threadgroup_barrier(mem_flags::mem_device);
    if (t != 0) return;
    uint n = links[PHYS_LINK_COLOURS + 3], used = 0;
    for (uint c = 0; c <= PHYS_LINK_COLOURS; ++c) at[c] = 0;
    for (uint k = 0; k < n; ++k) {
        uint w = kept[k], x = welds[w].info.x, y = welds[w].info.y;
        ulong free = ~(masks[x] | masks[y]);
        uint lo = uint(free), hi = uint(free >> 32);
        uint c = lo != 0 ? ctz(lo) : hi != 0 ? 32 + ctz(hi) : PHYS_LINK_COLOURS;
        if (c < PHYS_LINK_COLOURS) {
            masks[x] |= ulong(1) << c;
            masks[y] |= ulong(1) << c;
            used = max(used, c + 1);
        }
        colours[k] = c;
        at[c] += 1;
    }
    uint sum = 0;
    for (uint c = 0; c <= PHYS_LINK_COLOURS; ++c) { links[c] = sum; uint count = at[c]; at[c] = sum; sum += count; }
    links[PHYS_LINK_COLOURS + 1] = sum;
    links[PHYS_LINK_COLOURS + 2] = used;
    for (uint k = 0; k < n; ++k) {
        uint w = kept[k];
        order[at[colours[k]]++] = w;
        masks[welds[w].info.x] = 0;
        masks[welds[w].info.y] = 0;
    }
}

// The step's breaks into its slot of the ring, in body order (the dust's seeds follow it: a run is the same every time),
// by one threadgroup: each thread a run of bodies, their counts summed in order.
kernel void physicsFractureEventsKernel(constant PhysicsFractureParams&   fp     [[buffer(1)]],
                                        device const PhysicsBody*         bodies [[buffer(2)]],
                                        device const PhysicsFractureNode* nodes  [[buffer(3)]],
                                        device const uint4*               clock  [[buffer(8)]],
                                        device const uint*                broke  [[buffer(10)]],
                                        device uint4*                     ring   [[buffer(11)]],
                                        uint t [[thread_index_in_threadgroup]],
                                        uint width [[threads_per_threadgroup]])
{
    threadgroup uint before[1024];
    uint n = fp.counts.x, per = (n + width - 1) / width, a = min(t * per, n), b = min(a + per, n);
    uint mine = 0;
    for (uint i = a; i < b; ++i) mine += broke[i];
    before[t] = mine;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t == 0) {
        uint sum = 0;
        for (uint k = 0; k < width; ++k) { uint c = before[k]; before[k] = sum; sum += c; }
        uint step = clock[0].x - 1;   // (the apply kernel moved it on)
        ring[step % PHYS_RING_SLOTS] = uint4(step + 1, min(sum, PHYS_RING_EVENTS), 0, 0);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint slot = (clock[0].x - 1) % PHYS_RING_SLOTS, at = before[t];
    device PhysicsBreakEvent* events = (device PhysicsBreakEvent*)(ring + PHYS_RING_SLOTS) + slot * PHYS_RING_EVENTS;
    for (uint i = a; i < b && at < PHYS_RING_EVENTS; ++i) {
        if (broke[i] == 0) continue;
        PhysicsBreakEvent e;
        e.position = float4(bodies[i].position.xyz, bodies[i].invInertia.w);
        e.velocity = float4(bodies[i].velocity.xyz, nodes[i].extra.w);
        events[at++] = e;
    }
}
