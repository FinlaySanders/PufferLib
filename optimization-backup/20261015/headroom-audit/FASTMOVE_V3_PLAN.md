# Fast move v3 — plan (2026-10-15), profile-backed. No engine code until reviewed.

## Question and decision rule
Q: can the fast monster move fall from ~550 cycles per call to <= 250, bit-exact, by changing representation and code shape
rather than rules? Rule: each milestone must (a) pass every exactness gate (8-game hash, 34 goldens + fuzz, rotation-16 hash,
16.7M-decision corpus, CG oracle for every new maintained structure, live-learning digest) and (b) show the targeted phase's share
falling in the host-perf attribution and >= +1% native rotation-16 steps/s; otherwise revert.

## Evidence (v1.9 PGO twin with debug info, rotation 16, P-core; census over 227M eligible moves, hash 7a111519 unchanged)
Whole step: m_move_fast 32.6% of cycles, 36.1% of mispredicts, 23.0% of DSB misses; 25.2 KB hot code + 3.6 KB cold; ~79 calls per
agent step; ~1,000 instructions, ~9.2 mispredicts, ~550 cycles per call; 3.3 RNG draws per eligible move (min 2).
| phase | cycles | mispredicts | DSB misses | L1i misses | instructions (callgrind) | how often (per 100 fast moves) |
|---|---:|---:|---:|---:|---:|---|
| object search | 30.3% | 33.0% | 34.8% | 23.5% | 17.7% | runs 38.5; 2.57 objects each; target found 19.4 |
| legal-moves window | 20.3% | 20.5% | 25.3% | 30.1% | 15.7% | plain 93.4 / fallback 6.1; door rules 11.3; worm test 8.8 |
| candidate selection | 19.4% | 20.7% | 18.7% | 20.6% | 15.1% | candidates mean 2.56 (0: 18.4%); track hits 61.8, track skips 59.5 |
| post-move rules (2 display checks ~6.2%) | 11.5% | 11.2% | 8.5% | 11.2% | 16.5% | moved 81.2; object at destination 4.7; hide 4.3 |
| line of fire, load, likes | 7.2% | 6.6% | 4.4% | 6.2% | 7.0% | lined_up 66.7 (true 0.4); load walk 93.0 |
| entry, intent, track following, execution, helpers | 11.3% | 8.0% | 8.4% | 8.5% | 28% | approach 66.5 / flee 24.3 / random 8.7 |
Hottest single line: the box gather (mt2_box_objects) = 10.5% of fast-move cycles, 15% of its mispredicts. Object search has the
lowest efficiency (17.7% of instructions, 30.3% of cycles). Dispatcher (dochug_fast, inlined into dochug) is another 4.7% of the
step; after a move it calls find_offensive in 69.8 of 100 moves (inventory walk + lined_up again).

## Design by phase (target share of today's fast-move cycles)
M1 cheap exact cuts (expect -8..-10%): lined_up only when it can draw (Upolyd) or the geometry lines up, for every appr (v1.8 did
   appr != 1; in_line is true 0.4% of the time); display-check fast path when the hero has no special senses (cansee + room-glyph +
   gbuf compare, no m_at); one object-search body instead of two (box list and cursor share an iterator); rare branches (fallback
   mfndpos, door rules, worm test, attackm, leprechaun, post-move pickups) out of line as cold noinline functions.
M2 object interest (30% -> ~10%): per-object interest category set at placement (coin, practical, magical, non-mineral gem, boulder,
   rock, corpse, other) maintained in per-column category bitmaps by nh_pile_update (already per cell). A monster's likes select the
   categories; skip the search when the box holds none (exact: every other object hits `continue` with no draws or effects), gather
   only candidate objects otherwise (still fobj order, still the original body per object). First step: census of searches whose box
   holds no object of interest to that monster (bounds the skip).
M3 window + selection as one bitmask kernel (40% -> ~20%): one combined per-column "not plain" bitmap maintained by the writers
   (3 loads instead of 12); candidates stay a bitmask (no poss[] materialisation); distances from a per-bit offset table; track
   membership as a mask; the sequential loop keeps only what draws (track-hit rn2 and appr==0 reservoir rn2) in candidate order,
   with take/skip branch-free. Same candidate order, same draws, same choice.
M4 per-monster load cache and offensive-item bits (7% + dispatcher): curr_mon_load maintained at minvent/owt writers with a CG
   recompute oracle; per-monster class bits of carried items so find_offensive's outcome is known without the walk (lined_up still
   called where it can draw).
M5 code shape: hot path <= ~8 KB (today ~9 KB holds 90% of samples inside 25 KB), PGO re-profile, then re-attribute.
Target: ~550 -> ~250 cycles per fast move ≈ -18% of step cycles (≈ +22% steps/s), plus front-end relief elsewhere.

## Measurement protocol per milestone
perf record attached AFTER warm-up (DELAY >= 34 s at 256 games; earlier attaches during warm-up lose the measured threads);
debug-info PGO twin (build_pgo.py <name> -g) for line attribution; fm_lines.py phase table; fmc census for frequencies;
callgrind fast-only (collect toggled in eligible moves) for instructions; native rotation-16 A/B on P-core 2, same session.
