"""A step of every world in the batch, its stages in the engine's order (PhysicsGPU.encodeSteps for a pile; the CPU's
beginStep, solveSubsteps, endStep):

    broad phase, links, who wakes            (broad.py)
    the step's start poses
    4 groups of 4 substeps (contactRefresh):
        the narrow phase (group 0: every owned pair; then the coloured ones of which a body moves)   (narrow.py)
        group 0: the colours                                                                         (colour.py)
        each substep: integrate (+ hold), pushes colour by colour, leftovers, velocities, kicks, leftovers
    the settle: sleep timers, who sleeps, sleeping                                                    (solve.py)

The colours' sizes are read back once a step (one sync), so each colour's launch is its own size.
"""
import time

import warp as wp

from . import broad, colour, solve

REFRESH = 4   # PhysicsWorld.contactRefresh


class Stepper:
    def __init__(self, batch, narrow_phase):
        """`narrow_phase(batch, refresh: bool)`: narrow.py's, writing every owned pair's contacts (refresh: only the
        coloured or left-over pairs of which a body moves)."""
        self.batch = batch
        self.narrow_phase = narrow_phase
        self.bodies, self.statics, self.pairs, self.worlds = solve.structs(batch)
        self.trace = False   # True: each stage synchronised and timed, printed (to find a stage that hangs or is slow)
        self._t = 0.0

    def _mark(self, label):
        if self.trace:
            wp.synchronize_device(self.batch.device)
            now = time.time()
            print(f"  {label}: {(now - self._t) * 1e3:.1f} ms", flush=True)
            self._t = now

    def step(self):
        b = self.batch
        n = b.counts["bodies"]
        if n == 0:
            return
        dev = b.device
        W = b.counts["worlds"]
        self._t = time.time()
        broad.broad_phase(b)
        self._mark("broad phase")
        wp.launch(solve.save_start, dim=n, device=dev, inputs=[self.bodies, b.start_pos, b.start_rot])
        args = [self.bodies, self.statics, self.pairs, self.worlds]
        starts, left = None, 0
        for g in range(b.substeps // REFRESH):
            self.narrow_phase(b, g > 0)
            self._mark(f"narrow phase {g}")
            if g == 0:
                starts, left = colour.colour_pairs(b)
                self._mark(f"colours ({len(starts) - 1}, {left} left over)")
            for _ in range(REFRESH):
                wp.launch(solve.integrate, dim=n, device=dev, inputs=[self.bodies, self.worlds, b.wake])
                self._pairs(solve.push_pairs, starts, args)
                if left:
                    wp.launch(solve.leftovers, dim=W, device=dev, inputs=[0] + args)
                wp.launch(solve.velocities, dim=n, device=dev, inputs=[self.bodies, self.worlds])
                self._pairs(solve.kick_pairs, starts, args)
                if left:
                    wp.launch(solve.leftovers, dim=W, device=dev, inputs=[1] + args)
            self._mark(f"substeps {g * REFRESH}-{g * REFRESH + REFRESH - 1}")
        wp.launch(solve.settle_timers, dim=n, device=dev, inputs=[self.bodies, self.worlds, b.start_pos, b.start_rot])
        wp.launch(solve.settle_who, dim=n, device=dev, inputs=[self.bodies, self.pairs, self.worlds, b.wake])
        wp.launch(solve.settle_apply, dim=n, device=dev, inputs=[self.bodies, b.wake])
        self._mark("settle")

    def _pairs(self, kernel, starts, args):
        for c in range(len(starts) - 1):
            k = int(starts[c + 1] - starts[c])
            if k:
                wp.launch(kernel, dim=k, device=self.batch.device, inputs=[self.batch.order, int(starts[c])] + args)
