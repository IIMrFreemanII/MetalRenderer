// The neural pile's step on the GPU (NeuralGPUStepper.swift; .claude/plans/neural-gpu-step.md): what the CPU's
// NeuralStepper does each step, as kernels in the frame's command buffer. This part is the graph, from the world's
// bodies, pairs and contacts as the physics step leaves them (PhysicsGPU.encodeStepper) to the network's input:
//   neuralAdvance        the velocity history (Rollout.Track.advance) and the step's poses (Track.capture)
//   neuralCountEdges     per body its edges (StepContacts.collect's pairs: owned, with contacts; a body pair two)
//   neuralScan           where each body's edges start, and how many (one threadgroup, no atomics)
//   neuralWriteEdges     the edges, in the CPU's order (GraphWriter.write's `put`), scaled
//   neuralWriteNodes     the nodes (GraphWriter.write), scaled, and who moves
//   neuralIncomingCount / neuralIncomingWrite   each node's incoming edges, in ascending edge order (a CSR)
// The CPU's are the reference (NeuralGPUStepperTests): the same edges in the same order, the features within 1e-5.
// Where the CPU divides or takes atan2 or a square root, these use metal::precise (the library builds in fast math).

constant uint NEURAL_NODE = 41, NEURAL_EDGE = 19;             // FeatureLayout.node, edge
constant uint NEURAL_NODE_STRIDE = 44, NEURAL_EDGE_STRIDE = 20;   // their rows here (16-byte aligned)
// The scale buffer: node means, node 1/std, edge means, edge 1/std (each a row of its stride).
constant uint NEURAL_SCALE_NODE_INV = 44, NEURAL_SCALE_EDGE_MEAN = 88, NEURAL_SCALE_EDGE_INV = 108;

inline float3 neuralDivide(float3 v, float d) {
    return float3(precise::divide(v.x, d), precise::divide(v.y, d), precise::divide(v.z, d));
}
inline float neuralLength(float3 v) { return precise::sqrt(v.x * v.x + v.y * v.y + v.z * v.z); }

// stepVelocity (Features.swift).
inline float3 neuralStepVelocity(float3 x0, float3 x1, float dt) { return neuralDivide(x1 - x0, dt); }

// stepAngular: 2 log(q1 q0*) / dt, the shorter way.
inline float3 neuralStepAngular(float4 q0, float4 q1, float dt) {
    float4 d = quatMul(q1, float4(-q0.xyz, q0.w));
    if (d.w < 0.0f) d = -d;
    float3 v = d.xyz;
    float s = neuralLength(v);
    if (!(s > 1e-8f)) return neuralDivide(2.0f * v, dt);
    return neuralDivide(v, s) * precise::divide(2.0f * precise::atan2(s, d.w), dt);
}

// The bodies' velocities before the step's commands (NeuralStepper.commandsWillRun).
kernel void neuralBeforeCommandsKernel(constant NeuralParams&    np     [[buffer(0)]],
                                       device const PhysicsBody* bodies [[buffer(1)]],
                                       device float4*            before [[buffer(2)]],
                                       uint i [[thread_position_in_grid]])
{
    if (i >= np.counts.x) return;
    before[2 * i] = bodies[i].velocity;
    before[2 * i + 1] = bodies[i].angular;
}

// The history's rows on one (rows 1, 2 to 0, 1; row 2 the step velocity from the last step's poses to now, plus the
// commands' kicks), or on the first step all three the bodies' own velocities; then the step's poses.
// `history`: [3][B][6] floats, rows t - 2, t - 1, t. `poses`: per body position (w 0) and rotation.
kernel void neuralAdvanceKernel(constant NeuralParams&    np      [[buffer(0)]],
                                device const PhysicsBody* bodies  [[buffer(1)]],
                                device float*             history [[buffer(2)]],
                                device float4*            poses   [[buffer(3)]],
                                device const float4*      before  [[buffer(4)]],
                                uint i [[thread_position_in_grid]])
{
    uint B = np.counts.x;
    if (i >= B) return;
    PhysicsBody b = bodies[i];
    float3 v, w;
    if (np.counts.y == 0) {
        v = b.velocity.xyz;
        w = b.angular.xyz;
        for (uint k = 0; k < 2; ++k) {
            device float* row = history + (k * B + i) * 6;
            row[0] = v.x; row[1] = v.y; row[2] = v.z; row[3] = w.x; row[4] = w.y; row[5] = w.z;
        }
    } else {
        for (uint k = 0; k < 2; ++k) {
            device float* to = history + (k * B + i) * 6;
            device const float* from = history + ((k + 1) * B + i) * 6;
            for (uint c = 0; c < 6; ++c) to[c] = from[c];
        }
        float dt = np.step.x;
        v = neuralStepVelocity(poses[2 * i].xyz, b.position.xyz, dt);
        w = neuralStepAngular(poses[2 * i + 1], b.rotation, dt);
        if (np.counts.z != 0) {
            v += b.velocity.xyz - before[2 * i].xyz;
            w += b.angular.xyz - before[2 * i + 1].xyz;
        }
    }
    device float* now = history + (2 * B + i) * 6;
    now[0] = v.x; now[1] = v.y; now[2] = v.z; now[3] = w.x; now[4] = w.y; now[5] = w.z;
    poses[2 * i] = float4(b.position.xyz, 0.0f);
    poses[2 * i + 1] = b.rotation;
}

// Whether entry e is a pair with edges: its owner's, with contacts (StepContacts.collect).
inline bool neuralHasEdges(device const PhysicsPair* pairs, uint e) { return pairs[e].link == e && pairs[e].contacts > 0; }

kernel void neuralCountEdgesKernel(constant NeuralParams&    np     [[buffer(0)]],
                                   device const PhysicsPair* pairs  [[buffer(5)]],
                                   device const uint*        counts [[buffer(6)]],
                                   device uint*              edgeCounts [[buffer(7)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= np.counts.x) return;
    uint n = 0;
    for (uint m = 0; m < counts[i]; ++m) {
        uint e = i * PHYS_PAIRS + m;
        if (neuralHasEdges(pairs, e)) n += (pairs[e].partner & PHYS_STATIC) != 0 ? 1u : 2u;
    }
    edgeCounts[i] = n;
}

// An exclusive scan of `counts` ([n]) into `starts` ([n + 1], starts[n] the total), by one threadgroup of 1024: each
// thread a run of the counts in order, the runs' sums scanned across the group. With `args`, the total's threadgroups
// of 64 for an indirect dispatch over it (x, 1, 1).
kernel void neuralScanKernel(device const uint* counts [[buffer(0)]],
                             device uint*       starts [[buffer(1)]],
                             constant uint&     n      [[buffer(2)]],
                             device uint*       args   [[buffer(3)]],
                             uint t [[thread_index_in_threadgroup]],
                             uint width [[threads_per_threadgroup]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint group [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint sums[32];
    uint run = (n + width - 1) / width, lo = min(t * run, n), hi = min(lo + run, n);
    uint mine = 0;
    for (uint k = lo; k < hi; ++k) mine += counts[k];
    uint before = simd_prefix_exclusive_sum(mine);
    if (lane == 31) sums[group] = before + mine;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (group == 0) {
        uint groups = (width + 31) / 32;
        uint s = lane < groups ? sums[lane] : 0u;
        sums[lane] = simd_prefix_exclusive_sum(s);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint at = sums[group] + before;
    for (uint k = lo; k < hi; ++k) {
        starts[k] = at;
        at += counts[k];
    }
    if (t == width - 1) {
        starts[n] = at;
        args[0] = (at + 63) / 64;
        args[1] = 1;
        args[2] = 1;
    }
}

// What the edges read of a body: its history's row t (raw) and its pose (the step's).
struct NeuralEdgeInputs {
    device const float*        history;
    device const float4*       poses;
    device const NeuralBody*   constants;
    device const float*        scale;
    uint B;
    float perContact;
};

inline float3 neuralVelocityAt(NeuralEdgeInputs in, uint n, float3 r) {
    device const float* h = in.history + (2 * in.B + n) * 6;
    return float3(h[0], h[1], h[2]) + cross(float3(h[3], h[4], h[5]), r);
}

// GraphWriter.write's `put`: the edge into `receiver` from `sender` (itself, for a static), scaled.
inline void neuralPut(NeuralEdgeInputs in, device float* edges, device uint* senders, device uint* receivers, uint edge,
                      uint r, uint s, bool isStatic, float sep, float3 normal, float3 pr, float3 ps, float count)
{
    float f[NEURAL_EDGE_STRIDE];
    for (uint k = 0; k < NEURAL_EDGE_STRIDE; ++k) f[k] = 0.0f;
    float3 xr = in.poses[2 * r].xyz, rr = pr - xr;
    float3 relative = -neuralVelocityAt(in, r, rr);
    if (!isStatic) {
        float3 xs = in.poses[2 * s].xyz, rs = ps - xs, d = xs - xr;
        f[0] = d.x; f[1] = d.y; f[2] = d.z;
        f[3] = precise::divide(neuralLength(d), max(in.constants[r].kind.w + in.constants[s].kind.w, 1e-4f));
        f[11] = rs.x; f[12] = rs.y; f[13] = rs.z;
        relative += neuralVelocityAt(in, s, rs);
    } else {
        f[18] = 1.0f;
    }
    f[4] = sep;
    f[5] = normal.x; f[6] = normal.y; f[7] = normal.z;
    f[8] = rr.x; f[9] = rr.y; f[10] = rr.z;
    f[14] = count * in.perContact;
    f[15] = relative.x; f[16] = relative.y; f[17] = relative.z;
    device float* o = edges + edge * NEURAL_EDGE_STRIDE;
    for (uint k = 0; k < NEURAL_EDGE; ++k) {
        o[k] = (f[k] - in.scale[NEURAL_SCALE_EDGE_MEAN + k]) * in.scale[NEURAL_SCALE_EDGE_INV + k];
    }
    o[NEURAL_EDGE] = 0.0f;
    senders[edge] = s;
    receivers[edge] = r;
}

// Body i's edges from edgeStarts[i]: its owned pairs with contacts in their order, each by its deepest contact (the
// first of the least separation), a body pair as two edges (into A, then into B), a static one as one.
// `entryEdge[e]`: the pair's first edge, for the incoming lists.
kernel void neuralWriteEdgesKernel(constant NeuralParams&      np         [[buffer(0)]],
                                   device const PhysicsBody*   bodies     [[buffer(1)]],
                                   device const float*         history    [[buffer(2)]],
                                   device const float4*        poses      [[buffer(3)]],
                                   device const PhysicsBody*   statics    [[buffer(4)]],
                                   device const PhysicsPair*   pairs      [[buffer(5)]],
                                   device const uint*          counts     [[buffer(6)]],
                                   device const uint*          edgeStarts [[buffer(7)]],
                                   device const PhysicsContact* contacts  [[buffer(8)]],
                                   device const NeuralBody*    constants  [[buffer(9)]],
                                   device const float*         scale      [[buffer(10)]],
                                   device float*               edges      [[buffer(11)]],
                                   device uint*                senders    [[buffer(12)]],
                                   device uint*                receivers  [[buffer(13)]],
                                   device uint*                entryEdge  [[buffer(14)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= np.counts.x) return;
    NeuralEdgeInputs in = {history, poses, constants, scale, np.counts.x, np.step.y};
    PhysicsBody a = bodies[i];
    uint edge = edgeStarts[i];
    for (uint m = 0; m < counts[i]; ++m) {
        uint e = i * PHYS_PAIRS + m;
        if (!neuralHasEdges(pairs, e)) continue;
        PhysicsPair pair = pairs[e];
        bool isStatic = (pair.partner & PHYS_STATIC) != 0;
        PhysicsBody b = isStatic ? statics[pair.partner & ~PHYS_STATIC] : bodies[pair.partner];
        device const PhysicsContact* c = contacts + e * PHYS_CONTACTS;
        uint deepest = 0;
        for (uint k = 1; k < pair.contacts; ++k) if (c[k].normal.w < c[deepest].normal.w) deepest = k;
        PhysicsContact d = c[deepest];
        float3 n = d.normal.xyz;
        float3 ra = quatRotate(a.rotation, d.anchorA.xyz) - n * d.anchorA.w;
        float3 rb = quatRotate(b.rotation, d.anchorB.xyz) + n * d.anchorB.w;
        float3 pa = a.position.xyz + ra, pb = b.position.xyz + rb;
        float count = float(pair.contacts);
        entryEdge[e] = edge;
        if (!isStatic) {
            neuralPut(in, edges, senders, receivers, edge, i, pair.partner, false, d.normal.w, n, pa, pb, count);
            neuralPut(in, edges, senders, receivers, edge + 1, pair.partner, i, false, d.normal.w, -n, pb, pa, count);
            edge += 2;
        } else {
            neuralPut(in, edges, senders, receivers, edge, i, i, true, d.normal.w, n, pa, pb, count);
            edge += 1;
        }
    }
}

// GraphWriter.write's nodes, scaled, and who moves (`moving`: 1 for a body that moves this step, the held one too).
kernel void neuralWriteNodesKernel(constant NeuralParams&    np        [[buffer(0)]],
                                   device const PhysicsBody* bodies    [[buffer(1)]],
                                   device const float*       history   [[buffer(2)]],
                                   device const float4*      poses     [[buffer(3)]],
                                   device const NeuralBody*  constants [[buffer(9)]],
                                   device const float*       scale     [[buffer(10)]],
                                   constant PhysicsGrab&     grab      [[buffer(15)]],
                                   device float*             nodes     [[buffer(16)]],
                                   device float*             moving    [[buffer(17)]],
                                   uint i [[thread_position_in_grid]])
{
    uint B = np.counts.x;
    if (i >= B) return;
    NeuralBody c = constants[i];
    float r = c.more.y;
    float f[NEURAL_NODE_STRIDE];
    for (uint k = 0; k < NEURAL_NODE_STRIDE; ++k) f[k] = 0.0f;
    for (uint k = 0; k < 3; ++k) {   // u(t), ω(t), then t - 1, t - 2: rows 2, 1, 0
        device const float* h = history + ((2 - k) * B + i) * 6;
        for (uint j = 0; j < 6; ++j) f[6 * k + j] = h[j] * (j < 3 ? 1.0f : r);
    }
    float3 x = poses[2 * i].xyz;
    float4 q = poses[2 * i + 1];
    float3 ex = quatRotate(q, float3(1, 0, 0)), ey = quatRotate(q, float3(0, 1, 0));
    f[18] = ex.x; f[19] = ex.y; f[20] = ex.z;
    f[21] = ey.x; f[22] = ey.y; f[23] = ey.z;
    f[24] = c.kind.x; f[25] = c.kind.y; f[26] = c.kind.z;
    f[27] = c.extents.x; f[28] = c.extents.y; f[29] = c.extents.z;
    f[30] = c.extents.w;
    f[31] = c.moments.x; f[32] = c.moments.y; f[33] = c.moments.z;
    f[34] = c.moments.w; f[35] = c.more.x;
    uint flags = bodies[i].info.y;
    bool held = grab.target.w > 0.0f && grab.body == i;
    if (held) {
        float3 pull = grab.target.xyz - (x + quatRotate(q, grab.anchor.xyz));
        f[36] = 1.0f;
        f[37] = pull.x; f[38] = pull.y; f[39] = pull.z;
    }
    f[40] = (flags & PHYS_ASLEEP) != 0 ? 1.0f : 0.0f;
    bool moves = (flags & (PHYS_ASLEEP | PHYS_DISABLED | PHYS_KINEMATIC)) == 0 || (held && (flags & PHYS_DISABLED) == 0);
    moving[i] = moves ? 1.0f : 0.0f;
    device float* o = nodes + i * NEURAL_NODE_STRIDE;
    for (uint k = 0; k < NEURAL_NODE; ++k) o[k] = (f[k] - scale[k]) * scale[NEURAL_SCALE_NODE_INV + k];
    for (uint k = NEURAL_NODE; k < NEURAL_NODE_STRIDE; ++k) o[k] = 0.0f;
}

// Node r's incoming edges, from its pair entries (every pair it is in is in its list): an entry it owns gives the
// pair's first edge (into r), another's the owner's second (into r). `count`: how many.
inline uint neuralIncoming(device const PhysicsPair* pairs, device const uint* counts, device const uint* entryEdge, uint r,
                           thread uint* out)
{
    uint n = 0;
    for (uint m = 0; m < counts[r]; ++m) {
        uint e = r * PHYS_PAIRS + m, owner = pairs[e].link;
        if (owner == PHYS_NONE || pairs[owner].contacts == 0) continue;
        if (out) out[n] = entryEdge[owner] + (owner == e ? 0u : 1u);
        n += 1;
    }
    return n;
}

kernel void neuralIncomingCountKernel(constant NeuralParams&    np       [[buffer(0)]],
                                      device const PhysicsPair* pairs    [[buffer(5)]],
                                      device const uint*        counts   [[buffer(6)]],
                                      device uint*              incomingCounts [[buffer(7)]],
                                      uint r [[thread_position_in_grid]])
{
    if (r >= np.counts.x) return;
    incomingCounts[r] = neuralIncoming(pairs, counts, nullptr, r, nullptr);
}

// Node r's incoming edges in ascending order, from incomingStarts[r] (the CSR GraphTensors.incoming's lists are).
kernel void neuralIncomingWriteKernel(constant NeuralParams&    np        [[buffer(0)]],
                                      device const PhysicsPair* pairs     [[buffer(5)]],
                                      device const uint*        counts    [[buffer(6)]],
                                      device const uint*        incomingStarts [[buffer(7)]],
                                      device const uint*        entryEdge [[buffer(14)]],
                                      device uint*              incoming  [[buffer(18)]],
                                      uint r [[thread_position_in_grid]])
{
    if (r >= np.counts.x) return;
    uint list[PHYS_PAIRS];
    uint n = neuralIncoming(pairs, counts, entryEdge, r, list);
    for (uint k = 1; k < n; ++k) {   // (insertion sort: at most 16)
        uint x = list[k];
        int j = int(k) - 1;
        while (j >= 0 && list[j] > x) { list[j + 1] = list[j]; --j; }
        list[j + 1] = x;
    }
    device uint* o = incoming + incomingStarts[r];
    for (uint k = 0; k < n; ++k) o[k] = list[k];
}
