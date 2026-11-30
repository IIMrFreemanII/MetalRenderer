"""The step's colours (Physics.metal physColourPairs, not `extra`; PhysicsCPU+Colours.swift colourPairs).

The pairs with contacts their owner keeps ("live") are compacted in entry order by a scan. Jones–Plassmann over them:
each round, a pair outranking every uncoloured live pair beside it (through either body; priority the hash of its
world-local entry, ties to the higher entry) takes the lowest colour none beside it has. Rounds are a fixed 64 (the
engine's most); a pair still uncoloured after them is left over, solved one after another in entry order. Pairs of
different worlds never share a body, so one colouring over the batch is each world's own.
"""
import numpy as np
import warp as wp

from .wmath import COLOURS, LEFTOVER, MODULE_OPTIONS, NONE, ONE_SIDED, PAIRS, STATIC, ctz32, priority

wp.set_module_options(MODULE_OPTIONS)

ROUNDS = 64   # PhysicsWorld.maxRounds


@wp.kernel
def mark_live(world_of: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32),
              pair_count: wp.array(dtype=wp.uint32), pair_link: wp.array(dtype=wp.uint32),
              pair_contacts: wp.array(dtype=wp.uint32), pair_pad: wp.array(dtype=wp.uint32),
              live_flag: wp.array(dtype=wp.int32)):
    e = wp.tid()
    i = e // PAIRS
    slot = e - i * PAIRS
    one_sided = pair_pad[e] == ONE_SIDED
    pair_pad[e] = NONE
    el = wp.uint32(e - body_first[world_of[i]] * PAIRS)
    live = slot < int(pair_count[i]) and pair_link[e] == el and pair_contacts[e] > wp.uint32(0)
    if live and one_sided:
        pair_pad[e] = LEFTOVER
    if live:
        live_flag[e] = 1
    else:
        live_flag[e] = 0


@wp.kernel
def compact(live_flag: wp.array(dtype=wp.int32), live_at: wp.array(dtype=wp.int32), live: wp.array(dtype=wp.int32)):
    e = wp.tid()
    if live_flag[e] != 0:
        live[live_at[e]] = e


@wp.func
def outranks(i: int, e: int, first: int, pair_count: wp.array(dtype=wp.uint32), pair_link: wp.array(dtype=wp.uint32),
             pair_contacts: wp.array(dtype=wp.uint32), pair_pad: wp.array(dtype=wp.uint32)) -> bool:
    """physOutranks: uncoloured pair e (global) outranks every other uncoloured pair with contacts body i (global) is in."""
    el = wp.uint32(e - first * PAIRS)
    mine = priority(el)
    for n in range(int(pair_count[i])):
        ql = pair_link[i * PAIRS + n]
        if ql == NONE or ql == el:
            continue
        q = first * PAIRS + int(ql)
        if pair_contacts[q] == wp.uint32(0) or pair_pad[q] != NONE:
            continue
        theirs = priority(ql)
        if theirs > mine or (theirs == mine and ql > el):
            return False
    return True


@wp.func
def colours_around(i: int, e: int, first: int, pair_count: wp.array(dtype=wp.uint32),
                   pair_link: wp.array(dtype=wp.uint32), pair_contacts: wp.array(dtype=wp.uint32),
                   pair_pad: wp.array(dtype=wp.uint32)) -> wp.uint32:
    el = wp.uint32(e - first * PAIRS)
    used = wp.uint32(0)
    for n in range(int(pair_count[i])):
        ql = pair_link[i * PAIRS + n]
        if ql == NONE or ql == el:
            continue
        q = first * PAIRS + int(ql)
        if pair_contacts[q] == wp.uint32(0) or pair_pad[q] >= wp.uint32(COLOURS):
            continue
        used = used | (wp.uint32(1) << pair_pad[q])
    return used


@wp.kernel
def win(live: wp.array(dtype=wp.int32), world_of: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32),
        pair_count: wp.array(dtype=wp.uint32), pair_partner: wp.array(dtype=wp.uint32),
        pair_link: wp.array(dtype=wp.uint32), pair_contacts: wp.array(dtype=wp.uint32),
        pair_pad: wp.array(dtype=wp.uint32), won: wp.array(dtype=wp.int32)):
    j = wp.tid()
    e = live[j]
    i = e // PAIRS
    first = body_first[world_of[i]]
    code = pair_partner[e]
    w = pair_pad[e] == NONE and outranks(i, e, first, pair_count, pair_link, pair_contacts, pair_pad)
    if w and (code & STATIC) == wp.uint32(0):
        w = outranks(first + int(code), e, first, pair_count, pair_link, pair_contacts, pair_pad)
    if w:
        won[j] = 1
    else:
        won[j] = 0


@wp.kernel
def take(live: wp.array(dtype=wp.int32), world_of: wp.array(dtype=wp.int32), body_first: wp.array(dtype=wp.int32),
         pair_count: wp.array(dtype=wp.uint32), pair_partner: wp.array(dtype=wp.uint32),
         pair_link: wp.array(dtype=wp.uint32), pair_contacts: wp.array(dtype=wp.uint32),
         pair_pad: wp.array(dtype=wp.uint32), won: wp.array(dtype=wp.int32)):
    """A round's winners share no body, nor a pair beside one: each reads colours no other is writing."""
    j = wp.tid()
    if won[j] == 0:
        return
    e = live[j]
    i = e // PAIRS
    first = body_first[world_of[i]]
    code = pair_partner[e]
    used = colours_around(i, e, first, pair_count, pair_link, pair_contacts, pair_pad)
    if (code & STATIC) == wp.uint32(0):
        used = used | colours_around(first + int(code), e, first, pair_count, pair_link, pair_contacts, pair_pad)
    pair_pad[e] = ctz32(~used)


@wp.kernel
def tally(live: wp.array(dtype=wp.int32), pair_pad: wp.array(dtype=wp.uint32), colour_count: wp.array(dtype=wp.int32)):
    j = wp.tid()
    e = live[j]
    if pair_pad[e] == NONE:
        pair_pad[e] = LEFTOVER
    c = pair_pad[e]
    if c < wp.uint32(COLOURS):
        wp.atomic_add(colour_count, int(c), 1)
    else:
        wp.atomic_add(colour_count, COLOURS, 1)


@wp.kernel
def scatter(live: wp.array(dtype=wp.int32), pair_pad: wp.array(dtype=wp.uint32), colour_start: wp.array(dtype=wp.int32),
            colour_fill: wp.array(dtype=wp.int32), order: wp.array(dtype=wp.int32)):
    """Each colour's pairs in a run of `order` (their order inside a colour doesn't matter: they share no body)."""
    j = wp.tid()
    e = live[j]
    c = pair_pad[e]
    if c < wp.uint32(COLOURS):
        order[colour_start[int(c)] + wp.atomic_add(colour_fill, int(c), 1)] = e


def colour_pairs(batch) -> tuple[np.ndarray, int]:
    """The colours: (each colour's start in batch.order, with the end last; the leftover pairs' count). Reads 33
    counts back from the GPU, once a step (the colours' launches' sizes)."""
    entries = batch.counts["entries"]
    dev = batch.device
    if entries == 0:
        return np.zeros(1, np.int64), 0
    wp.launch(mark_live, dim=entries, device=dev,
              inputs=[batch.world_of_body, batch.body_first, batch.pair_count, batch.pair_link, batch.pair_contacts,
                      batch.pair_pad, batch.live_flag])
    wp.utils.array_scan(batch.live_flag, batch.live_at, inclusive=False)
    wp.launch(compact, dim=entries, device=dev, inputs=[batch.live_flag, batch.live_at, batch.live])
    last = entries - 1
    n_live = int(batch.live_at.numpy()[last] + batch.live_flag.numpy()[last])
    batch.colour_count.zero_()
    batch.colour_fill.zero_()
    if n_live == 0:
        return np.zeros(1, np.int64), 0
    args = [batch.live, batch.world_of_body, batch.body_first, batch.pair_count, batch.pair_partner, batch.pair_link,
            batch.pair_contacts, batch.pair_pad, batch.won]
    for _ in range(ROUNDS):
        wp.launch(win, dim=n_live, device=dev, inputs=args)
        wp.launch(take, dim=n_live, device=dev, inputs=args)
    wp.launch(tally, dim=n_live, device=dev, inputs=[batch.live, batch.pair_pad, batch.colour_count])
    counts = batch.colour_count.numpy()
    starts = np.concatenate([[0], np.cumsum(counts[:COLOURS])]).astype(np.int64)
    used = int(np.max(np.nonzero(counts[:COLOURS])[0]) + 1) if counts[:COLOURS].any() else 0
    batch.colour_start = wp.array(starts[:COLOURS].astype(np.int32), dtype=wp.int32, device=dev)
    wp.launch(scatter, dim=n_live, device=dev,
              inputs=[batch.live, batch.pair_pad, batch.colour_start, batch.colour_fill, batch.order])
    return starts[:used + 1], int(counts[COLOURS])
