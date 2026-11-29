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
constant uint NEURAL_NODE_STRIDE = 48, NEURAL_EDGE_STRIDE = 24;   // their rows here (multiples of 8: the GEMMs' K)
// The scale buffer: node means, node 1/std, edge means, edge 1/std (each a row of its stride), then the targets'
// means and spreads (8 floats each, at 128 and 136).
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
                                device const uint*        flags   [[buffer(21)]],   // started, kicked (neuralSetFlags)
                                uint i [[thread_position_in_grid]])
{
    uint B = np.counts.x;
    if (i >= B) return;
    PhysicsBody b = bodies[i];
    float3 v, w;
    if (flags[0] == 0) {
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
        if (flags[1] != 0) {
            v += b.velocity.xyz - before[2 * i].xyz;
            w += b.angular.xyz - before[2 * i + 1].xyz;
        }
    }
    device float* now = history + (2 * B + i) * 6;
    now[0] = v.x; now[1] = v.y; now[2] = v.z; now[3] = w.x; now[4] = w.y; now[5] = w.z;
    poses[2 * i] = float4(b.position.xyz, 0.0f);
    poses[2 * i + 1] = b.rotation;
}

// The stepper's flags (whether a step ran since the start, whether this step's commands ran), set between dispatches
// so that no step's values go through the frame's constants: flags[k] = value[k], unless that is ~0 (kept).
kernel void neuralSetFlagsKernel(device uint*       flags [[buffer(21)]],
                                 device const uint* value [[buffer(22)]],
                                 uint t [[thread_position_in_grid]])
{
    if (t != 0) return;
    for (uint k = 0; k < 2; ++k) if (value[k] != 0xFFFFFFFFu) flags[k] = value[k];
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
    for (uint k = NEURAL_EDGE; k < NEURAL_EDGE_STRIDE; ++k) o[k] = 0.0f;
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

// MARK: The network (GNNInference's forward: ContactGNN+Inference.swift)
//
// Every pass reads its weights from one buffer (GNNWeightPack: a Dense layer [in][out] row-major, then its bias; a
// LayerNorm's gain and bias), at offsets in floats (`NeuralOp.at`, `at2`). GNNInference's round, 10 passes there, is
// two here (the fused blocks below): the edge update (a = relu(e · W_e + b + p[s, :W] + p[r, W:]), m = a · W_2 + b,
// e = e + LN(m)) and the node update (u = relu([h, Σ incoming e] · W_n1 + b), v = u · W_n2 + b, h = h + LN(v), then the
// next round's p = h · W_sr). The encoders are those blocks too, the decoder one of its own. The edge passes read
// their row count from the GPU (`rows[op.dims.x]`, the scan's total) and are dispatched indirectly (neuralEdgeArgs):
// no CPU readback. Sums are in fixed orders (the products step through K by 8, the incoming lists in order): the same
// bits every call, and the same as the unfused passes were.

#include <metal_simdgroup_matrix>

constant uint NEURAL_RELU = 1, NEURAL_BIAS = 2, NEURAL_ROWS_FROM = 4, NEURAL_RESIDUAL = 8;
constant uint NEURAL_WIDTH = 128, NEURAL_PER = NEURAL_WIDTH / 32;   // ContactGNN.Config.width (the app's: 128)

inline uint neuralRows(constant NeuralOp& op, device const uint* rows) {
    return (op.dims.w & NEURAL_ROWS_FROM) != 0 ? rows[op.dims.x] : op.dims.x;
}

// The edge passes' indirect arguments from the edge count (`starts[n]`): the blocks' groups of 8 rows [0..2], of 16
// [3..5], of 32 [6..8].
kernel void neuralEdgeArgsKernel(device const uint* starts [[buffer(0)]],
                                 constant uint&     n      [[buffer(1)]],
                                 device uint*       args   [[buffer(2)]],
                                 uint t [[thread_position_in_grid]])
{
    if (t != 0) return;
    uint E = starts[n];
    args[0] = (E + 7) / 8;   args[1] = 1;                 args[2] = 1;
    args[3] = (E + 15) / 16; args[4] = 1;                 args[5] = 1;
    args[6] = (E + 31) / 32; args[7] = 1;                 args[8] = 1;
}

// MARK: The moves (Rollout.moveBodies, Rollout.hold)

constant uint NEURAL_SCALE_TARGET_MEAN = 128, NEURAL_SCALE_TARGET_STD = 136;

// integrate (Features.swift): a step of v, w from x, q.
inline void neuralIntegrate(thread float3& x, thread float4& q, float3 v, float3 w, float dt) {
    float lw = neuralLength(w), angle = lw * dt;
    float4 turn;
    if (angle > 1e-8f) {
        float3 axis = neuralDivide(w, lw);
        turn = float4(axis * precise::sin(angle / 2.0f), precise::cos(angle / 2.0f));
    } else {
        turn = float4(w * (dt / 2.0f), 1.0f);
    }
    float4 q1 = quatMul(turn, q);
    float l = precise::sqrt(q1.x * q1.x + q1.y * q1.y + q1.z * q1.z + q1.w * q1.w);
    x = x + v * dt;
    q = float4(precise::divide(q1.x, l), precise::divide(q1.y, l), precise::divide(q1.z, l), precise::divide(q1.w, l));
}

inline bool neuralFinite(float3 x, float4 q) { return all(isfinite(x)) && all(isfinite(q)); }

// Each moving body stepped by the network's output (un-normalised: out x std + mean; the angular part over the spin
// radius) from its history's u(t), ω(t); one whose step isn't finite stays where it is (counted in `failures`).
kernel void neuralMoveKernel(constant NeuralParams&   np        [[buffer(0)]],
                             device PhysicsBody*      bodies    [[buffer(1)]],
                             device const float*      history   [[buffer(2)]],
                             device const NeuralBody* constants [[buffer(9)]],
                             device const float*      scale     [[buffer(10)]],
                             device const float*      moving    [[buffer(17)]],
                             device const float*      out       [[buffer(19)]],
                             device atomic_uint*      failures  [[buffer(20)]],
                             uint i [[thread_position_in_grid]])
{
    uint B = np.counts.x;
    if (i >= B || !(moving[i] > 0.0f)) return;
    float d[6];
    for (uint k = 0; k < 6; ++k) d[k] = out[i * 6 + k] * scale[NEURAL_SCALE_TARGET_STD + k] + scale[NEURAL_SCALE_TARGET_MEAN + k];
    device const float* h = history + (2 * B + i) * 6;
    float r = constants[i].more.y;
    float3 v = float3(h[0], h[1], h[2]) + float3(d[0], d[1], d[2]);
    float3 w = float3(h[3], h[4], h[5]) + neuralDivide(float3(d[3], d[4], d[5]), r);
    PhysicsBody b = bodies[i];
    float3 x = b.position.xyz, x1 = x;
    float4 q = b.rotation, q1 = q;
    neuralIntegrate(x1, q1, v, w, np.step.x);
    if (!neuralFinite(x1, q1)) { atomic_fetch_add_explicit(failures, 1u, memory_order_relaxed); return; }
    b.prevPosition = float4(x, b.prevPosition.w);
    b.prevRotation = q;
    b.position = float4(x1, b.position.w);
    b.rotation = q1;
    b.velocity = float4(v, b.velocity.w);
    b.angular = float4(w, b.angular.w);
    if ((b.info.y & PHYS_ASLEEP) != 0) {   // (the held body, as the solver's integrate wakes it)
        b.info.y &= ~PHYS_ASLEEP;
        b.prevPosition.w = 0.0f;
    }
    bodies[i] = b;
}

// The held body pulled to the grab's target after the network's step, as the solver pulls it (`counts.w` times, once a
// substep), its step velocities then found from where it ends (Rollout.hold). One thread.
kernel void neuralHoldKernel(constant NeuralParams& np     [[buffer(0)]],
                             device PhysicsBody*    bodies [[buffer(1)]],
                             constant PhysicsGrab&  grab   [[buffer(15)]],
                             device const float*    moving [[buffer(17)]],
                             uint t [[thread_position_in_grid]])
{
    uint i = grab.body;
    if (t != 0 || !(grab.target.w > 0.0f) || i >= np.counts.x || !(moving[i] > 0.0f)) return;
    PhysicsBody before = bodies[i];
    float3 x0 = before.prevPosition.xyz;
    float4 q0 = before.prevRotation;
    for (uint s = 0; s < np.counts.w; ++s) physHold(bodies, grab, i);
    PhysicsBody b = bodies[i];
    if (!neuralFinite(b.position.xyz, b.rotation)) { bodies[i] = before; return; }
    float dt = np.step.x;
    b.velocity = float4(neuralStepVelocity(x0, b.position.xyz, dt), b.velocity.w);
    b.angular = float4(neuralStepAngular(q0, b.rotation, dt), b.angular.w);
    bodies[i] = b;
}

// MARK: Fused blocks: a round in two passes
//
// A GNN block (Linear, ReLU, Linear, LayerNorm, with or without the residual) on ROWS rows at a time, its intermediates
// in threadgroup memory, the weights read straight from the device (every K a multiple of 8: node rows 48 wide, edge
// rows 24, the encoders' first layers padded with zero rows):
//   neuralEdgeBlock: the edge encoder (edges -> e) or a round's edge update (e += LN(W2 relu(We e + b + p[s, :W] +
//     p[r, W:]) + b2)), in place;
//   neuralNodeBlock: the node encoder (nodes -> h) or a round's node update (h += LN(...) over [h, Σ incoming e]),
//     then the next round's edge-update node parts p = h W_sr (NEURAL_PROJECT);
//   neuralDecoder: out = W2 relu(W1 h + b1) + b2 (the output's 6 columns padded to 8).
// The sums keep GNNInference's orders (the incoming lists in order; a + p_s, then + p_r); the products sum in their own.
//
// T, the latents' type: float, or half (NeuralGPUStepper's float16: the weights, e, h, p and the threadgroup's
// intermediates in half, as GNNInference's float16 keeps its latents; the products accumulate in float, the sums,
// biases and norms are float, the output float). ROWS: 8 or 16 rows a threadgroup (NeuralGPUStepper picks by the body
// count: 8 a step's fewer passes' latency; for big piles, where each group reads the weights again, 16 in float, 32 in
// half). 256 threads, 8 simdgroups of 16 columns, each ROWS / 8 x 2 accumulators of 8 x 8; ROWS x 128 values of T twice:
// 2 to 16 KB of threadgroup memory, several groups a core (32 rows of float, 32 KB, one group a core, was four times
// slower). The kernels' names: neural<Block><8|16> in float, neural<Block>Half<8|16> in half (Half16: 32 rows).

constant uint NEURAL_GATHER = 16, NEURAL_PROJECT = 32, NEURAL_ENCODER = 64;
constant uint NEURAL_THREADS = 256, NEURAL_CJ = 2;

// acc += a (ROWS x K, row stride 128, threadgroup) · w (K x C, device), columns c0... (the simdgroup's 16).
template <typename T, uint ROWS>
inline void neuralBlockGemm(thread simdgroup_float8x8 (&acc)[ROWS / 8][NEURAL_CJ], threadgroup const T* a, uint K,
                            device const T* w, uint C, uint c0)
{
    for (uint k = 0; k < K; k += 8) {
        simdgroup_matrix<T, 8, 8> x[ROWS / 8], y[NEURAL_CJ];
        for (uint i = 0; i < ROWS / 8; ++i) simdgroup_load(x[i], a + 8 * i * NEURAL_WIDTH + k, NEURAL_WIDTH);
        for (uint j = 0; j < NEURAL_CJ; ++j) simdgroup_load(y[j], w + k * C + c0 + 8 * j, C);
        for (uint i = 0; i < ROWS / 8; ++i) for (uint j = 0; j < NEURAL_CJ; ++j) simdgroup_multiply_accumulate(acc[i][j], x[i], y[j], acc[i][j]);
    }
}

template <uint ROWS>
inline void neuralClear(thread simdgroup_float8x8 (&acc)[ROWS / 8][NEURAL_CJ]) {
    for (uint i = 0; i < ROWS / 8; ++i) for (uint j = 0; j < NEURAL_CJ; ++j) acc[i][j] = simdgroup_float8x8(0.0f);
}

// The accumulators into `out` (ROWS x 128 of T), rounded to T.
template <typename T, uint ROWS>
inline void neuralStore(thread simdgroup_float8x8 (&acc)[ROWS / 8][NEURAL_CJ], threadgroup T* out, uint c0) {
    for (uint i = 0; i < ROWS / 8; ++i) for (uint j = 0; j < NEURAL_CJ; ++j) {
        simdgroup_matrix<T, 8, 8> m;
        m.thread_elements()[0] = T(acc[i][j].thread_elements()[0]);
        m.thread_elements()[1] = T(acc[i][j].thread_elements()[1]);
        simdgroup_store(m, out + 8 * i * NEURAL_WIDTH + c0 + 8 * j, NEURAL_WIDTH);
    }
}

// Rows of `m` (+ bias) LayerNormed (gain, beta), plus `base`'s rows when `residual`, into `out` (device, rows < R)
// and, with `keep`, back into `base`'s rows. A simdgroup ROWS / 8 rows, a lane 4 columns; in float.
template <typename T, uint ROWS>
inline void neuralBlockNorm(threadgroup const T* m, device const float* bias, device const float* gain, device const float* beta,
                            float eps, threadgroup T* base, bool residual, device T* out, bool keep, uint r0, uint R, uint lane, uint sg)
{
    for (uint rr = sg * (ROWS / 8); rr < (sg + 1) * (ROWS / 8); ++rr) {
        float v[NEURAL_PER];
        float s = 0;
        for (uint i = 0; i < NEURAL_PER; i++) { uint c = lane + 32 * i; v[i] = float(m[rr * NEURAL_WIDTH + c]) + bias[c]; s += v[i]; }
        float mean = simd_sum(s) / float(NEURAL_WIDTH);
        float q = 0;
        for (uint i = 0; i < NEURAL_PER; i++) { float d = v[i] - mean; q += d * d; }
        float inv = precise::rsqrt(simd_sum(q) / float(NEURAL_WIDTH) + eps);
        for (uint i = 0; i < NEURAL_PER; i++) {
            uint c = lane + 32 * i;
            float o = (residual ? float(base[rr * NEURAL_WIDTH + c]) : 0.0f) + (v[i] - mean) * inv * gain[c] + beta[c];
            if (keep) base[rr * NEURAL_WIDTH + c] = T(o);
            if (r0 + rr < R) out[(r0 + rr) * NEURAL_WIDTH + c] = T(o);
        }
    }
}

// op: dims (rows or their index, K, -, flags), at (input row stride, W1, b1, W2), at2 (b2, gain, beta, -), more.x eps.
// `wm`: the matrices (T); `weights`: the biases and norms (float), at the same offsets.
template <typename T, uint ROWS>
inline void neuralEdgeBlock(constant NeuralOp& op, device const float* edges, device T* e, device const T* wm,
                            device const float* weights, device const uint* rows, device const T* p, device const uint* senders,
                            device const uint* receivers, threadgroup T* tx, threadgroup T* ta, uint tile, uint t, uint lane, uint sg)
{
    uint R = neuralRows(op, rows), r0 = tile * ROWS, K = op.dims.y, xs = op.at.x, W = NEURAL_WIDTH;
    if (r0 >= R) return;
    bool gather = (op.dims.w & NEURAL_GATHER) != 0, residual = (op.dims.w & NEURAL_RESIDUAL) != 0;
    bool encoder = (op.dims.w & NEURAL_ENCODER) != 0;
    for (uint q = t; q < ROWS * K; q += NEURAL_THREADS) {
        uint rr = q / K, k = q % K;
        tx[rr * W + k] = r0 + rr >= R ? T(0) : encoder ? T(edges[(r0 + rr) * xs + k]) : e[(r0 + rr) * xs + k];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_float8x8 acc[ROWS / 8][NEURAL_CJ];
    uint c0 = sg * 8 * NEURAL_CJ;
    neuralClear<ROWS>(acc);
    neuralBlockGemm<T, ROWS>(acc, tx, K, wm + op.at.y, W, c0);
    neuralStore<T, ROWS>(acc, ta, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const float* b1 = weights + op.at.z;
    for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) {
        uint rr = q / W, c = q % W, j = r0 + rr;
        float v = float(ta[q]) + b1[c];
        if (gather && j < R) {
            v = v + float(p[senders[j] * 2 * W + c]);
            v = v + float(p[receivers[j] * 2 * W + W + c]);
        }
        ta[q] = j < R ? T(max(v, 0.0f)) : T(0);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralClear<ROWS>(acc);
    neuralBlockGemm<T, ROWS>(acc, ta, W, wm + op.at.w, W, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralStore<T, ROWS>(acc, ta, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralBlockNorm<T, ROWS>(ta, weights + op.at2.x, weights + op.at2.y, weights + op.at2.z, op.more.x, tx, residual, e, false, r0, R, lane, sg);
}

// op: dims (rows, K of the encoder's input, -, flags), at (input row stride, W1, b1, W2), at2 (b2, gain, beta, W_sr),
// more.x eps. The update's W1 is [2W][W]: its first W rows take h, the rest the incoming sums.
template <typename T, uint ROWS>
inline void neuralNodeBlock(constant NeuralOp& op, device const float* nodes, device T* h, device const T* wm, device const float* weights,
                            device const T* e, device const uint* incomingStarts, device const uint* incoming, device T* p,
                            threadgroup T* th, threadgroup T* ts, uint tile, uint t, uint lane, uint sg)
{
    uint N = op.dims.x, r0 = tile * ROWS, W = NEURAL_WIDTH;
    if (r0 >= N) return;
    bool encoder = (op.dims.w & NEURAL_ENCODER) != 0;
    simdgroup_float8x8 acc[ROWS / 8][NEURAL_CJ];
    uint c0 = sg * 8 * NEURAL_CJ;
    neuralClear<ROWS>(acc);
    device const T* w1 = wm + op.at.y;
    if (encoder) {
        uint K = op.dims.y, xs = op.at.x;
        for (uint q = t; q < ROWS * K; q += NEURAL_THREADS) {
            uint rr = q / K, k = q % K;
            ts[rr * W + k] = r0 + rr < N ? T(nodes[(r0 + rr) * xs + k]) : T(0);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        neuralBlockGemm<T, ROWS>(acc, ts, K, w1, W, c0);
    } else {
        for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) {
            uint rr = q / W, c = q % W, n = r0 + rr;
            float s = 0;
            if (n < N) {
                th[q] = h[n * W + c];
                for (uint k = incomingStarts[n]; k < incomingStarts[n + 1]; ++k) s += float(e[incoming[k] * W + c]);
            } else {
                th[q] = T(0);
            }
            ts[q] = T(s);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        neuralBlockGemm<T, ROWS>(acc, th, W, w1, W, c0);
        neuralBlockGemm<T, ROWS>(acc, ts, W, w1 + W * W, W, c0);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralStore<T, ROWS>(acc, ts, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const float* b1 = weights + op.at.z;
    for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) ts[q] = T(max(float(ts[q]) + b1[q % W], 0.0f));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralClear<ROWS>(acc);
    neuralBlockGemm<T, ROWS>(acc, ts, W, wm + op.at.w, W, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralStore<T, ROWS>(acc, ts, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    neuralBlockNorm<T, ROWS>(ts, weights + op.at2.x, weights + op.at2.y, weights + op.at2.z, op.more.x, th, !encoder, h, true, r0, N, lane, sg);
    if ((op.dims.w & NEURAL_PROJECT) == 0) return;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // p = h W_sr ([W][2W]), a half of its columns at a time through `ts`.
    for (uint part = 0; part < 2; ++part) {
        neuralClear<ROWS>(acc);
        neuralBlockGemm<T, ROWS>(acc, th, W, wm + op.at2.w + part * W, 2 * W, c0);
        neuralStore<T, ROWS>(acc, ts, c0);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) {
            uint rr = q / W, c = q % W;
            if (r0 + rr < N) p[(r0 + rr) * 2 * W + part * W + c] = ts[q];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

// op: dims (rows, -, -, -), at (-, W1, b1, W2 padded to [W][8]), at2 (b2, -, -, -). out: [N][6] float.
template <typename T, uint ROWS>
inline void neuralDecoder(constant NeuralOp& op, device const T* h, device const T* wm, device const float* weights,
                          device float* out, threadgroup T* th, threadgroup T* tu, uint tile, uint t, uint sg)
{
    uint N = op.dims.x, r0 = tile * ROWS, W = NEURAL_WIDTH;
    if (r0 >= N) return;
    for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) th[q] = r0 + q / W < N ? h[(r0 + q / W) * W + q % W] : T(0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_float8x8 acc[ROWS / 8][NEURAL_CJ];
    uint c0 = sg * 8 * NEURAL_CJ;
    neuralClear<ROWS>(acc);
    neuralBlockGemm<T, ROWS>(acc, th, W, wm + op.at.y, W, c0);
    neuralStore<T, ROWS>(acc, tu, c0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const float* b1 = weights + op.at.z;
    for (uint q = t; q < ROWS * W; q += NEURAL_THREADS) tu[q] = T(max(float(tu[q]) + b1[q % W], 0.0f));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // The output: 8 columns (6 used), the first simdgroup's first column block.
    if (sg == 0) {
        simdgroup_float8x8 o[ROWS / 8];
        for (uint i = 0; i < ROWS / 8; ++i) o[i] = simdgroup_float8x8(0.0f);
        for (uint k = 0; k < W; k += 8) {
            simdgroup_matrix<T, 8, 8> y;
            simdgroup_load(y, wm + op.at.w + k * 8, 8);
            for (uint i = 0; i < ROWS / 8; ++i) {
                simdgroup_matrix<T, 8, 8> x;
                simdgroup_load(x, tu + 8 * i * W + k, W);
                simdgroup_multiply_accumulate(o[i], x, y, o[i]);
            }
        }
        threadgroup float* to = (threadgroup float*)th;   // (h is read: its room takes ROWS x 8 floats)
        for (uint i = 0; i < ROWS / 8; ++i) simdgroup_store(o[i], to + 8 * i * 8, 8);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup const float* to = (threadgroup const float*)th;
    device const float* b2 = weights + op.at2.x;
    for (uint q = t; q < ROWS * 6; q += NEURAL_THREADS) {
        uint rr = q / 6, c = q % 6;
        if (r0 + rr < N) out[(r0 + rr) * 6 + c] = to[rr * 8 + c] + b2[c];
    }
}

// The kernels: each block at 8 and 16 rows a group, in float and in half (the threadgroup memory is the kernel's to declare).
#define NEURAL_EDGE_BLOCK_KERNEL(NAME, T, R) \
kernel void NAME(constant NeuralOp& op [[buffer(0)]], device const float* edges [[buffer(1)]], device const float* weights [[buffer(2)]], \
                 device T* e [[buffer(3)]], device const uint* rows [[buffer(4)]], device const T* p [[buffer(5)]], \
                 device const uint* senders [[buffer(6)]], device const uint* receivers [[buffer(7)]], device const T* wm [[buffer(8)]], \
                 uint tile [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]], \
                 uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]]) { \
    threadgroup T tx[R * NEURAL_WIDTH], ta[R * NEURAL_WIDTH]; \
    neuralEdgeBlock<T, R>(op, edges, e, wm, weights, rows, p, senders, receivers, tx, ta, tile, t, lane, sg); \
}
#define NEURAL_NODE_BLOCK_KERNEL(NAME, T, R) \
kernel void NAME(constant NeuralOp& op [[buffer(0)]], device const float* nodes [[buffer(1)]], device const float* weights [[buffer(2)]], \
                 device T* h [[buffer(3)]], device const T* e [[buffer(4)]], device const uint* incomingStarts [[buffer(5)]], \
                 device const uint* incoming [[buffer(6)]], device T* p [[buffer(7)]], device const T* wm [[buffer(8)]], \
                 uint tile [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]], \
                 uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]]) { \
    threadgroup T th[R * NEURAL_WIDTH], ts[R * NEURAL_WIDTH]; \
    neuralNodeBlock<T, R>(op, nodes, h, wm, weights, e, incomingStarts, incoming, p, th, ts, tile, t, lane, sg); \
}
#define NEURAL_DECODER_KERNEL(NAME, T, R) \
kernel void NAME(constant NeuralOp& op [[buffer(0)]], device const T* h [[buffer(1)]], device const float* weights [[buffer(2)]], \
                 device float* out [[buffer(3)]], device const T* wm [[buffer(8)]], \
                 uint tile [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]], \
                 uint sg [[simdgroup_index_in_threadgroup]]) { \
    threadgroup T th[R * NEURAL_WIDTH], tu[R * NEURAL_WIDTH]; \
    neuralDecoder<T, R>(op, h, wm, weights, out, th, tu, tile, t, sg); \
}
NEURAL_EDGE_BLOCK_KERNEL(neuralEdgeBlock8Kernel, float, 8)
NEURAL_EDGE_BLOCK_KERNEL(neuralEdgeBlock16Kernel, float, 16)
NEURAL_EDGE_BLOCK_KERNEL(neuralEdgeBlockHalf8Kernel, half, 8)
NEURAL_EDGE_BLOCK_KERNEL(neuralEdgeBlockHalf16Kernel, half, 32)
NEURAL_NODE_BLOCK_KERNEL(neuralNodeBlock8Kernel, float, 8)
NEURAL_NODE_BLOCK_KERNEL(neuralNodeBlock16Kernel, float, 16)
NEURAL_NODE_BLOCK_KERNEL(neuralNodeBlockHalf8Kernel, half, 8)
NEURAL_NODE_BLOCK_KERNEL(neuralNodeBlockHalf16Kernel, half, 32)
NEURAL_DECODER_KERNEL(neuralDecoder8Kernel, float, 8)
NEURAL_DECODER_KERNEL(neuralDecoder16Kernel, float, 16)
NEURAL_DECODER_KERNEL(neuralDecoderHalf8Kernel, half, 8)
NEURAL_DECODER_KERNEL(neuralDecoderHalf16Kernel, half, 32)
