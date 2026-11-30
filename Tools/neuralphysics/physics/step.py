"""A step of every world in the batch, its stages in the engine's order (PhysicsGPU.encodeSteps for a pile; the CPU's
beginStep, solveSubsteps, endStep):

    begin()  broad phase, links, who wakes (applied)          (broad.py, solve.apply_wake)
             the step's start poses, every owned pair's contacts   (narrow.py)
    solve()  the colours                                      (colour.py)
             4 groups of 4 substeps (contactRefresh): after the first, the contacts again of the coloured pairs of
             which a body moves; each substep integrate (+ hold), pushes colour by colour, leftovers, velocities,
             kicks, leftovers                                 (solve.py)
    end()    the settle: sleep timers, who sleeps, sleeping   (solve.py)

A network's step (rollout.py) runs begin(), its own move in place of solve(), then end().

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

    def begin(self):
        """The step's start (the CPU's beginStep): the broad phase, links, who wakes (applied), the start poses, every
        owned pair's contacts. What a network's step reads (contacts.collect) is there after it."""
        b = self.batch
        n = b.counts["bodies"]
        if n == 0:
            return
        dev = b.device
        self._t = time.time()
        broad.broad_phase(b)
        wp.launch(solve.apply_wake, dim=n, device=dev, inputs=[self.bodies, b.wake])
        self._mark("broad phase")
        wp.launch(solve.save_start, dim=n, device=dev, inputs=[self.bodies, b.start_pos, b.start_rot])
        self.narrow_phase(b, False)
        self._mark("narrow phase 0")

    def solve(self):
        """The solver (the CPU's solveSubsteps): the colours, then 16 substeps, the contacts refreshed every 4."""
        b = self.batch
        n = b.counts["bodies"]
        if n == 0:
            return
        dev = b.device
        W = b.counts["worlds"]
        args = [self.bodies, self.statics, self.pairs, self.worlds]
        starts, left = colour.colour_pairs(b)
        self._mark(f"colours ({len(starts) - 1}, {left} left over)")
        for g in range(b.substeps // REFRESH):
            if g > 0:
                self.narrow_phase(b, True)
                self._mark(f"narrow phase {g}")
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

    def end(self):
        """The step's end (the CPU's endStep): sleep timers, who sleeps, sleeping."""
        b = self.batch
        n = b.counts["bodies"]
        if n == 0:
            return
        dev = b.device
        wp.launch(solve.settle_timers, dim=n, device=dev, inputs=[self.bodies, self.worlds, b.start_pos, b.start_rot])
        wp.launch(solve.settle_who, dim=n, device=dev, inputs=[self.bodies, self.pairs, self.worlds, b.wake])
        wp.launch(solve.settle_apply, dim=n, device=dev, inputs=[self.bodies, b.wake])
        self._mark("settle")

    def step(self):
        """A solver step: begin, solve, end."""
        self.begin()
        self.solve()
        self.end()

    def _pairs(self, kernel, starts, args):
        for c in range(len(starts) - 1):
            k = int(starts[c + 1] - starts[c])
            if k:
                wp.launch(kernel, dim=k, device=self.batch.device, inputs=[self.batch.order, int(starts[c])] + args)
