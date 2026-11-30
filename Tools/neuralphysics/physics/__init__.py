"""The engine's rigid-body step for piles (PhysicsCPU / Shaders/Physics.metal's plain path) in Warp, many worlds at once.

    layout.py   the batch: worlds files (NeuralPhysicsTrainer export-worlds) as one structure of arrays
    wmath.py    quaternions and the small helpers, as PhysicsMath / Physics.metal write them
    broad.py    the hash grid keyed by (world, cell), each body's nearest 16 partners, links and waking
    narrow.py   the narrow phase: samples against SDFs, the four-point manifold (geometry.py: the distances)
    colour.py   Jones-Plassmann colours of the pairs with contacts, per world, and the colours' lists
    solve.py    the substeps' kernels: integrate, hold, pushes, velocities, kicks; the settle
    step.py     a step: the stages in the engine's order

Pair partner codes, links and entries stay world-local, as the engine numbers them (entry = body * 16 + slot, a
static's code its index | 0x80000000): the colours' priorities hash local entries, so a batch colours each world as
the engine does, and its pairs compare with the engine's traces as they are.

Every kernel module takes wmath.MODULE_OPTIONS (no adjoints, no multiply-adds the source doesn't write).
"""
