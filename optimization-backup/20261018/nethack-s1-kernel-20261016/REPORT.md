# S1a offline kernel bench, slice 1: movement window + selection (2026-10-16 09:20)

## Trace
NH_MT2_KTRACE build of v2.4a (patch_ktrace.py, nh_ktrace.h): one 160-byte record per fast move with the window inputs as the engine
holds them (column words nonrock/occupied/bad/door for omx-1..omx+1, origin special/gas, rmflags of the 9 cells, mtrack[4], goal, appr,
flags incl. the lazily computed predicates evaluated eagerly: can_unlock, cant_squeeze_thru, worm_cross) and outputs (plain, cnt, chi,
new position, moved) plus every rn2 the selection consumed (n, result). Pure reads only: the trace build reproduces the 8-game hash
948bc4a0d1ab2b7b. kt16.bin = 16 games x 4,608 steps (warm 4096 + 512), every 8th fast move: 755,291 records, 715,195 plain windows (94.7%).

Traced distribution (plain): appr +1 78%, -1 13%, 0 9%; no candidate 20.7%, one 20.5%, two 20.1%, 3+ 38.7%; a track entry in the window
58.6%; draws per decision 0: 50%, 1: 28%, 2: 10%, 3+: 12%; door in window 16%, NODIAG 9%, cant_squeeze 3%, shortsighted 0, worm_cross 0.

## Kernels (bench.c; all bit-exact on all 715,195 plain decisions: outputs and every draw)
| version | instr/decision (callgrind, incl ~24 call overhead) | P-core ns (cache-resident) | E-core ns | notes |
|---|---:|---:|---:|---|
| ref = transcription of the v2.4a statements | 440 | 24.0 | 41.6 | scalar min/max loop |
| k1 = branch-free door/squeeze/worm, fixed 9-lane scalar min/max | 550 | 24.6 | 46.3 | more instructions, fewer mispredicts |
| k2 = early exits (no / one candidate), lazy track hits, vector min/max | 311 | 17.0 | 32.2 | |
| k3 = k2 + unsigned-range distance tests, table offsets | 303 | 16.5 | 30.4 | best |
Hardware counters (P-core, loop mode, ref/k1): IPC ~3.8, ~1.3 mispredicts per decision: the slice is instruction-bound.

## In-engine cost of the same slice (v2.4a callgrind atlas, per fast move)
monmove.c window+selection lines 216 + movement_masks.h helpers ~106 (track position bits 67, two-lane extractions 43) + SIMD part ~15
+ worm_cross/cant_squeeze calls 5 = ~340 instructions. Best kernel inline ~280: -18% instructions; ~-25-30% time for this slice
(~4 ns of ~20 ns per fast move, ~2% of an agent step if ported).

## What this says about S1
The slice's practical floor with the engine's data layout is ~280 instructions, not the ~60-100 the plan's essential-work estimate
implied: the in-engine code is within ~20% of it. A layout built for the kernel (per-cell flag bytes instead of column words, track
kept as window-relative bits, inputs packed per monster) could bring this slice to ~120-150, but needs new state kept at the writers.
Extrapolating slice by slice, an exact fast turn near ~500 instructions looks out of reach; ~900-1,000 is the realistic target for a
rewrite on today's layout (S1 -25-30%, ~10-12% of a step). Remaining bench work that would sharpen this: the object-search slice,
the post-move display checks, and eligibility + dispatch (together ~60% of the fast turn).

## Follow-up (2026-10-16 10:05): kernels 4/5 and the per-phase split of the whole fast turn
k4 = k3 + the four track entries in one SSE/AVX2 pass (byte subtract, saturating range test, maddubs index, sllv bits; per-candidate
hits by one compare) + the hero-distance test dropped (eligibility already requires Chebyshev distance > 1 and neither position
changes before the window). k5 = k4 + window from per-cell flag bytes (3 dword loads, pmovmskb + pext). Both bit-exact on all 715,195.
| | instr/decision (incl ~24 call) | P-core ns (cache-resident, quiet) | E-core ns |
|---|---:|---:|---:|
| ref | 440 | 24.0 | 41.9 |
| k3 | 313 | 16.3 | 30.6 |
| k4 | 236 | 11.8 | 26.1 |
| k5 (flag-byte layout) | 222 | 13.2 | 26.2 |
The new layout does not pay for this slice (fewer instructions, slower: pext latency, an extra array); the gain is in the code.

Per-phase split of the fast turn (v2.4a twin, perf cycles self+inlined, share of ALL step cycles; callgrind instructions per fast move
incl. called functions): window+selection 11.8% / 456 instr (incl. fallback mfndpos 50, RNG refill 16); object search 6.0% / 239;
entry 5.0% / 178; dispatch 3.1% / ~275 (incl. refills 38, attacks 21, find_offensive 19); post-move 3.1% / 168; eligibility 1.6% / 74;
execution 0.7% / 43. In-engine window+selection = ~23 ns per fast move, the same as the offline transcription (24 ns): the bench
is faithful, and k4 (11.8 ns) would save ~5-6% of a P-core step. Entry and search costs are spread over many lines, each <= 0.7%
of step cycles (lined_up geometry 0.68, objcat filter 0.53, tbx store 0.52, curr_mon_load 0.52, sobj_at(BOULDER) 0.51+0.15 -> pile
summary bit, set_apparxy 0.36, mt2_in_shop 0.31): no single fat slice there; a kernel pass might take ~30-40% of their 11%.
Next: port k4 into m_move_fast (exact by construction: same predicates; SEL oracle + gates + corpus), then the boulder pile bit.

## k4 in the engine (2026-10-16 09:04, exact: oracles silent incl. K4_ORACLE, gates 5/5, corpus 0, hashes)
vs pw_h999pt: P 44,914 -> 45,482 (+1.26%), E 30,123 -> 30,452 (+1.09%), early +0.85% / +1.34%, box 847.8K -> 864.1K (+1.93%).
Counters (P, per step): instructions -5.2% (-15.9K = -138 per fast move, as the bench predicted), cycles -1.2/-1.4%, branch misses
+3.5% (+45 per step): the early exits mispredict in the engine. k4b (branch-free: always track bits + both reductions, cmov
selection, cmov reservoir) queued (port/run_k4b.sh).
k4b (branch-free variant: always track bits, both reductions, cmov selections) is WORSE than k4: P +0.42%, E +0.28%, box +1.04%;
instructions -3.7% (it always does the full work), branch misses STILL +2.6-2.75%. So k4's extra mispredicts are not its early exits.
Candidates: the reordered shortsighted test (k4a == 1 first, a 78/22 data branch, where the original tested shortsighted early),
the cand / appr splits, or PGO layout aliasing. Next: per-line branch-miss attribution (perf, -g twins of base and k4). k4 stays the
best variant; the far-lane batch (fl) now runs on top of k4 (port/chain_fl2.sh).
fl (far-lane batch on k4: distfleeck out-of-range shortcut before the move, should_see distance-first, boulder pile bit in the search),
exact: P 45,475 -> 45,659 (+0.41%), E 30,433 -> 30,683 (+0.82%), early +1.49% / -0.27%, box 862.3K -> 869.2K (+0.80%); counters cycles
-0.6%, instructions +-0, branch misses -0.45% (skips loads, not instructions). KEPT.
NET (v2.4a + k4 + fl, session flags, all exact): P 45.7K (+46% vs landed 31.2K, +7.7% vs v2.3f), E 30.7K, box 869K (+43% / +10%).

## Branch-miss attribution (brmiss/, -g twins of base v2.4a and k4, host perf br_misp + cycles, P-core)
base 1,275 / k4 1,312 branch misses per step. The single biggest site in BOTH: the never-true shortsighted override tested appr == 1
first (base red-path test 16.1 per step, k4's k4a test 18.2): a 78/22 data branch. k4's own new branches add ~6-10 per step
(moved?, more than one remaining cell?, reservoir loop); the rest are scattered +-3-12 shifts at untouched sites (e.g. minr = 1 +12),
i.e. PGO layout effects. k4c = k4 with the level flag tested first.
k4c + fl vs k4 + fl (exact): P 45,631 -> 46,266 (+1.39%), E +0.73%, early +0.48% / +1.40%, box -0.87% (2 reps, rerun x4 queued);
counters cycles -1.15/-1.19%, branch misses -2.3/-2.4% (-31 per step).
Box rerun x4 interleaved: fl 867.3K (sd 2.1K) vs k4cfl 871.5K (sd 1.3K) = +0.49%, k4cfl ahead in all 4 pairs: the 2-rep -0.87% was noise.
NEW BEST pk_k4cfl (v2.4a + k4c + fl, session flags, exact): P 46.3K, E 30.9K, box ~871.5K.
