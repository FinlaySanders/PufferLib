# Box-step ledger (v1, 2026-10-16 20:45 UTC)

Engine pk_best4 (v2.4a kernel + k4c fl mb2 hd fe em gs ds2 ns2 dc xt). Harness = the box harness source (replay_s2.c / replay_pkA
lineage, packer headers_audit = headers_p + TSC audit hooks). Instructions: callgrind on replay_cgtp (64 games, 512 steps after
4096 warm). Cycles and mispredicts: host perf on replay_pkA, one P-core, 128 games (52.9K steps/s). Tool: ledger/ledger.py.

| subsystem | instr/step | instr % | cycles % | misp % | floor (rough) | gap / lever |
|---|---:|---:|---:|---:|---|---|
| monster turn (S1) | 168.6K | 57.6 | 46.9 | 46.8 | draw floor ~20-25 misp/step; ~60% of instr with a whole-turn kernel | ~5% (kernel v2), items 0.5-2% |
| packer (harness) | 17.5K | 6.0 | 8.2 | 10.6 | mostly delta-able (masks/tokens change little per step) | ~3-4% |
| obs, engine side | 16.9K | 5.8 | 7.4 | 5.8 | per-step inventory recomputes; needs an exact change signal | ~1-2% |
| vision | 12.6K | 4.3 | 6.9 | 11.7 | view_from cache + update loop | ~2% (vcs2 in flight) |
| upkeep + moveloop | 27.3K | 9.4 | 6.8 | 5.1 | one movement draw per monster per turn is required | ~1% |
| other (long tail) | 7.9K | 2.7 | 6.4 | 6.5 | - | - |
| RNG refill | 12.3K | 4.2 | 5.2 | 0.3 | draws fixed by exactness | <1% |
| display | 11.3K | 3.9 | 4.7 | 5.5 | newsym only where glyphs change | ~1% |
| hero turn | 5.7K | 1.9 | 3.3 | 3.3 | - | small |
| messages | 3.7K | 1.3 | 2.2 | 2.8 | - | small |
| timeouts / once per turn | 5.2K | 1.8 | 1.6 | 1.6 | prop scan skippable (tm in flight) | ~0.5% |
| harness loop | 0.8K | 0.3 | 0.6 | 0.1 | - | - |
| total | 292.6K | | | | | |

Observation path in detail (cycles): nethack_pack_obs 7.42 (10.1% of mispredicts), fill_obs 3.13, update_blstats 1.94 (7.7 calls
per step, ~480 instr each; only the last before the fill is read), nle_weight 1.21, update_inventory_method 0.42, puf_step 0.46.

## Waste checklist (applied per subsystem)
1. output nobody reads (sinks, dead stores, values overwritten before any read)
2. recomputation of unchanged inputs (generation counters, dirty sets)
3. loops that cannot act (one cheap pre-check)
4. the same pure function evaluated twice in one step
5. general code on a common special case (fast path / kernel)
6. pointer chasing and strided layouts
7. mispredicts on game state (branch-free forms, precomputed bits)

## Queue (expected gain per hour; exactness gate in brackets)
| item | subsystem | status | predicted |
|---|---|---|---|
| xt window kernel for boulder/garlic/trap windows | S1 | KEPT best4: P +2.56, E +1.68, box +1.10 (2 reps) | P +0.8..1.5 (under) |
| vt = vcs2 (15 bitmap could-see entries) + tm (timeout prop pre-check) | vision, timeouts | timing (best5), prescreen -1.12% instr | P +0.6..1.3 |
| s2a packer sweep 1: R1 rays once, CH search gates, DR SSE2 row update, PA+PC | packer | exact [mask+obs hash]; A/B queued | box harness P +1.0..2.0 |
| packer sweep 2: compute_mask inventory pass and per-verb loop, tokens, nle_* calls | packer | next | ~1% |
| blstats: gold counted once per call (pure, same result) | obs engine | candidate | ~0.3% |
| fill_obs object-glyph rows / inv_state | obs engine | candidate | ~0.5% |
| upkeep loop fusion when no monster can draw in mcalcdistress | upkeep | candidate | ~0.5-1% |
| whole-turn kernel v2 (far plain turn) | S1 | design | ~5% |

## Prediction record
| item | predicted | measured |
|---|---|---|
| mb2 | P +0.1 | P +1.23 |
| ds2 | P +0.3..0.6 | P +0.64 |
| nd (ns2 + dc) | instr -0.3..; P + | instr -0.76, P +0.63 |
| xt | instr -1.2..-1.8, P +0.8..1.5 | instr -1.75, P +2.56 (about +2.0 without a slow base rep) |
| vt | instr -1.0..-1.5, P +0.6..1.3 | instr -1.12, timing pending |

## Box measurement (2026-10-16 21:30)
The 4.5 s box window (2048 measured steps) was too short: best2 -> best5 read +1.6% (4 reps) while single-core on the same step
window read +3.8% (sched6) / +4.2% (box harness). With 8192 measured steps (~18 s) and 3 alternated reps: best2 913.5K (sd 0.2%),
best5 944.6K (sd 0.8%) = +3.4%. Not the scheduler (workers ~100% busy, barriers 1-2 ms) and not cache: box L2 load misses
0.034 (P) / 0.069 (E) per kinstr, lower than single-core (0.219 on P, the A=16 rotation). The box is thermally limited: package
mean ~91 C, max 100 C, all-core clocks P ~3.95 GHz / E ~3.9 GHz (single-core P up to 5.7 GHz); code changes move clocks < 1%.
PROTOCOL: box = replay_pkA 2048 24 8192 8192, >= 3 alternated reps (port/run6.sh, s2-sweep/box_long.sh).

## Fast-turn shape census (best5, 234.6M fast turns = 89.5 per agent step; port/patch_kshape.py)
Marginals: search 37.7%, appr != 1 31.1%, nomove 17.7%, door 13.8%, target 9.8%, near tail 5.8%, inrange 5.7%, xt 5.3%,
dest_obj 4.7%, dest_special 4.4%, hider 4.3%, muse 3.1%, hidestay 2.6%, lineup 1.8%, flee 0.8%, fallback 0.7%.
Shapes: no event 24.8%; + search 28.4%; + target 32.1%; + appr/track/nomove/xt 70.1%; + door/dest_obj/hider 85.6%.
Whole-turn kernel v2 first cut = the 70% shape (no dispatch events near the hero, no door rules, no special destination).
