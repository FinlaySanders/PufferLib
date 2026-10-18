# Whole-turn monster kernel v2 — design (2026-10-16 23:10)

## Question and decision rule
Can the common fast monster turn be executed by one straight-line routine (inputs gathered once, decisions mostly branch-free,
original RNG draw order) at <= ~600 instructions per turn instead of ~1,200, bit-exact? Rule: the offline bench must reach
<= 1.5x the budget before any engine port; the port must pass every gate (CG oracles, 5 gates, corpus, hashes, LIVE GATE
3 seeds x 150 epochs, live 1B seed under gdb before landing) and show >= +2% P-core on the 18 s box protocol.

## Target shape (kshape census, best5 stack, 234.6M fast turns = 89.5 per agent step)
In shape (70.1% of fast turns): no dispatch event near the hero (inrange / item use / spell), no hide-and-stay, no slow-path window,
no door rules, no special or object destination, not a hider; allowed: appr 0 / -1 / 1, track following, object search with or
without a target, no move, xt windows. Extension to 85.6%: doors, object at destination, hiders. Fleeing monsters stay on the
slow path (fe removed for live exactness; 0.8% of turns).

## Structure
A fast path inside the fast path, entered from dochug after mt2_eligible() and one shape test that needs no side effects:
out of hero range (d2mu > 64 after set_apparxy), no head_engr, no regions, species bits allow the shape. Junction exits hand the
partly executed turn to the existing code at fixed points, never re-executing a side effect:
J1 after the dispatch prefix (draws done) -> m_move_fast entry; J2 after the window when it is not plain -> fallback mfndpos;
J3 after the move when the destination is special -> the existing post-move. Inside the shape the kernel keeps today's kernels
(k4 selection, xt window, box gather) and removes the phase boundaries: hero distance, couldsee, should_see, likes and load
computed once; display checks through nh_newsym_moved_far's skip test inline.

## Plan
1. Trace corpus: NH_MT2_TRACE-style dump of in-shape turns (inputs: monster fields, 5x5 terrain/occupancy/pile/trap/door masks,
   11x11 object-category masks, hero state word, RNG position; outputs: draws, new position, mtrack, display calls, flags) from the
   mature corpus AND the live corpus (livecorpus/actions) -- a few million turns.
2. Offline bench: kernel as a standalone function replaying the trace bit-exactly; instructions (callgrind) and cycles per turn.
3. Port behind a runtime flag (default off), shadow-compare in CG builds, gates incl. the live gate, then timing.
Expected: ~5-7% of step cycles (fast turns ~34% of cycles, in-shape turns ~55% of those cycles, about a third removed).
