# The optimisation loop (adopted 2026-10-15 after fast-move M1: predicted +3%, got +0.4% from one item, two items negative)

Every candidate goes through all six steps in order. A step's output is a written artifact; no step is skipped.

1. MAP — where do cycles go, by SITUATION, on the build that ships (PGO).
   - top-down slots (retiring / front end / bad speculation / back end) for the whole step;
   - PRECISE samples (`:pp` = eventing IP: cycles, br_misp_retired, frontend_retired.dsb_miss/l1i_miss), per function and per line;
   - event census: how often each path runs and its cost per call.
   Artifact: region | share of step cycles | calls per step | cycles per call | dominant loss type.

2. BOUND — what is the most this region could give, measured causally, not by attribution.
   - attribution share = where to LOOK, never an estimate;
   - causal bound = slowdown measured when the region's work is executed TWICE (pure duplicate, exact behaviour) on PGO,
     interleaved A/B; removing the work saves about what duplicating it costs (first order);
   - essential floor = work that must stay (RNG draws, state writes, observable effects).
   Artifact: candidates ranked by causal bound x confidence / effort.

3. EXPLAIN — name the mechanism, from the CURRENT source (read it; confirm it is not already done):
   (a) work with no effect  -> census the no-op fraction (exact count), then skip with an exactness argument;
   (b) repeated work, same inputs -> memo with invalidation at every writer (fixed-clock memo was 1.5% of Ir);
   (c) general code for a dominant special situation -> specialise with the original as fallback (monster-turn kernel, +21%);
   (d) data-dependent mispredicting branch -> branch-free or table form, verified to remove the BRANCH, not the line after it;
   (e) code footprint -> only with a front-end counter showing the gain;
   (f) scattered state -> summary maintained at the writers, with an oracle that recomputes it.
   Artifact: mechanism, transformation, exactness argument (every writer of every invariant listed), what remains.

4. PREDICT — written before building: expected gain = causal bound x the fraction the transformation removes, with its basis
   (census fraction, duplicate-test slowdown). SPS gain ≈ 1 / (1 - c) - 1 for c = fraction of step cycles removed.

5. BUILD AND VERIFY — smallest change; gates in order: 8-game hash -> quick gates -> rotation-16 hash -> 16.7M corpus ->
   (at consolidation) live-learning digest; interleaved A/B on the PGO build, >= 2 reps, same session.
   Keep only if exact AND gain >= max(0.3%, 2 x rep spread) AND >= half the prediction; otherwise revert.

6. CALIBRATE — record prediction vs result and the reason for any miss; track the capture ratio by mechanism type and use it
   in step 4 for the next candidate.

Calibration so far (attribution ceilings, plain-build A/B):
| item | mechanism | predicted (attribution ceiling) | measured | why |
|---|---|---:|---:|---|
| v1.8 fixed-clock memo etc. | b, a | ~2-3% (Ir) | +2.4% (6 items) | no-op/repeat work removes whole calls: captures well |
| v1.9 trap gate etc. | a | ~1% (Ir) | null | work was already cheap after earlier gates |
| RNG lean (non-exact) | d/footprint | ~3% (Ir) | -1.2% trainer | instructions != cycles |
| M1-A lined_up gate | a | 1.2% of step | +0.4% | call was already cheap when failing early |
| M1-B track-hits table | d | 2.3% of step | -0.3% | instr -1.08% but real mispredicts +5.1%/kinstr: the rewrite added a data-dependent branch (host counters) |
| M1-C one search body | e | unknown | -0.35% (2 reps) | added a per-iteration mode test; no front-end gain |
Lesson: whole-call removal (a, b, c) captures; line-level micro-rewrites (d, e) predicted from imprecise attribution do not.

## Repair after the M1 post-mortem (2026-10-15 15:40)
Retro counts (callgrind, same workload): A instr -0.50% (time +0.4% plain, +0.22% PGO); B instr -1.08%, sim mispredicts -0.14%, yet
time -0.3%; C instr +0.11%, sim mispredicts -0.61%, time -0.35%. Host counters A vs A+B: real mispredicts per kinstr +5.1%, resteer
+3.3%, IPC -1.3% — B added a data-dependent window test per track entry where the original compare was branch-free.
None of the three models (line shares, exact instruction counts, simulated mispredicts) predicts changes of 1-2% in this code.
Rules added:
- Items expected < ~2% of step: no prediction; prototype + hardware A/B WITH counters (IPC, real mispredicts/kinstr, DSB share,
  resteer cycles) via the host perf server; the counters must explain the keep/revert.
- Predictions only for structural items (skip / specialise / memoise whole units of work).
- Never add a data-dependent branch to a hot path without a real-mispredict check; keep branch-free code branch-free.
- Keep/revert = exact AND consistently positive beyond rep spread (>= 3 reps on PGO); "half the prediction" is calibration only.
M1 outcome: keep A (+0.22% PGO, 3/3 reps + 2/2 plain); B and C reverted (source = v1.9 + A, lib f6fb391e plain / a0750097 PGO).

## M2 calibration and the waste census (2026-10-15 18:00)
M2 (object-interest categories): census 69.9% of searches have no interesting object (66.8% decidable from categories), 77% of loop
iterations removable; duplicate tests: gather +2.95%, interest tests +1.08% of step; predicted +2.8% (2-3.5%); measured +3.88% plain,
+3.79% PGO (3/3 reps each), exact (corpus 0, oracle 0). Host counters: IPC -0.9%, mispredicts/kinstr +1.3% — the whole gain is
~4.5% fewer instructions per step on the MATURE benchmark. CORRECTION 2026-10-15 18:10: the 8-game callgrind run (-0.4% Ir) was NOT
young (mean game clock 25.2K turns vs 27.6K); its 8 games are just less cluttered. Counters (v1.9+A -> v2.1, CG builds): search-loop
iterations 362.5M -> 80.1M on the 128-game benchmark (-78%, 46.7 removed per step) vs 2.45M -> 0.89M on the 8 games (-64%, 16.2 per step);
the new nh_objcat call costs 0.39% of Ir on the 8 games and nearly cancels the saving there. Small-sample callgrind is not a proxy.
Why above the prediction: the duplicate tests priced only the gather and the interest test; the per-object loop overhead (bounds,
m_at, pool checks) and the fallback cursor path (boxes with > 16 objects scan the floor-object index) were not duplicated, and both
shrink with the filter.
Counted (v1.9+A, 128 games): cursor fallbacks are 4.9% of searches but 38% of iterations (~32 objects each vs 2.7 on the box
path) plus a SIMD scan of the level's whole floor-object index; rocks count toward the 16-object cap, so the category-filtered gather
keeps most of these searches on the box path. The split of the +3.8% between fallback and per-object body is not measured. Duplicate tests are LOWER bounds: they miss fallback paths and per-iteration overhead outside the copied code.
| item | mechanism | predicted | measured | why |
|---|---|---:|---:|---|
| M2 object categories | a + f (no-effect skip via maintained summary) | +2.8% | +3.8% PGO | unpriced loop overhead and cursor fallback also removed |

THE WASTE CENSUS (now step 1b of MAP): for every hot loop, scan or repeated call, count
  (1) executions per agent step, (2) executions whose result changes state or outcome ("effective"), (3) whether the ineffective
  ones can be recognised in advance from a summary kept at the writers (per cell, per monster, per level), (4) fallback paths taken.
High ineffective fraction x causal cost (duplicate test, a lower bound) = the candidate list. Always on the mature benchmark.

## Waste census #1 (2026-10-15 18:20; v2.1, 128-game mature benchmark, CG build, obs hash unchanged)
Per agent step (7.02 game turns). PGO share = v1.9 PGO debug-twin cycle samples, innermost listed function in the inline chain.
| routine | runs/step | effective | PGO share | note |
|---|---:|---:|---:|---|
| movemon list visits | 323 (27.4/pass, 11.8 passes) | 33% act | ~2.0% visit loop + 1.7% acting checks | 66.5% of visits skip on movement < 12 |
| dmonsfree walk | 11.8 calls, 27.4 nodes each | 1.0% have a purge pending | 1.52% | exact skip on purge_monsters == 0 |
| mcalcdistress | 25.1 monsters/turn | 0.7% change anything | 1.46% (+regen/were) | 20.7% immobile; 0.13 draws/turn |
| mcalcmove | 176 | essential (one draw each) | 0.91% | |
| nh_newsym_moved_far | 140.6 | 1.7% reach full newsym | 2.01% | already the cheap check |
| newsym | 49.7 | 18.3% change a glyph | 1.47% + show_glyph 0.38% | call-site census needed |
| flush_screen | 9.7 | 17.9% (82.1% empty) | 1.03% | |
| find_offensive | 64.6 | 0.00% true; 63.6% early false | 0.78% + part of lined_up 1.15% | per-monster item summary needed |
| nh_timeout | 7.0 | n/a | 0.78% | |
| dosearch0 | 8.0 | 0.3% (draw or change) | 0.69% + t_at | |
| weight_cap (+acurr, inv_weight) | 25.2 | 3.6% differ from last | ~0.56% | many inputs; low value |
Monster-list walks together (movemon visits + dmonsfree + mcalcdistress + mcalcmove) ~5.9%: pointer-chase latency over ~27 monsters.

PREDICTION v2.2a (dmonsfree skip, mechanism a, whole-call removal): 1.52% of cycles x 99% skippable -> +1.5% SPS (range +1.0..+2.0%).
Census #1b (tail counters): of 46.1 monster visits per turn, 15.4 act; only 7.6 wasted visits sit after the last actor in a pass, so an
early exit would remove ~16% of visits; a per-turn movers array compacted after each pass removes ~2/3.
PREDICTION v2.2b (movers array, mechanism f: summary rebuilt in the turn-start walk, invalidated at every fmon writer): movemon visit
loop ~2.0% of PGO cycles x ~2/3 of visits removed, remaining visits cheaper (no pointer chase) -> +1.3% SPS (range +0.8..+1.8%).
RESULT v2.2a (18:40): exact (8-game hash, 5 quick gates, oracle 0, corpus 16,777,216 actions 0 mismatches, PGO gates 5/5).
PGO rot16: v2.1 39,393 / 39,236 / 39,428 (mean 39,352) vs v2.2a 39,927 / 39,963 / 39,971 (mean 39,954) = +1.53%, 3/3 reps positive.
Plain: +1.3% (v2.1 rep1 contaminated by a concurrent build, discarded). KEPT. PGO lib e72a82f8 saved as mt2pgo_v22a.
| v2.2a dmonsfree skip | a (whole-call removal) | +1.5% | +1.53% PGO | census no-op fraction x PGO cycle share captured fully |
RESULT v2.2b (19:10): exact (hash, gates, MOVERS_ORACLE 0, corpus 0) but PGO 39,978 -> 39,482 (-1.24%, 3/3 reps), plain -1.5%. REVERTED
(revert_mt2_v22b.py; rebuilt plain lib byte-identical to build_v22a 15da7977). Counters per step (2 pairs agree): cycles +1.05%,
instructions -0.0..-0.14%, mispredicts +1.45% (+25/step), L1d misses +1.4%, L2 misses +2.4..3.4%.
Why: the skipped visits were cheap (~2 instructions each net of the new loop test); the turn-start rebuild and per-pass compaction
added as many instructions and two data-dependent branches (movement >= 12 per monster) that mispredict; fewer monster structs touched
per pass also means colder lines for later readers. The ~2% "visit loop" PGO line share was mostly skid/latency charged to loop lines.
| v2.2b movers array | f (summary + skip) | +1.3% | -1.24% PGO | broke the no-new-data-dependent-branch rule; visit cost overestimated by line attribution |
Rule added: before building a skip, price ONE skipped execution (instructions + branches) and the bookkeeping per execution saved;
build only if bookkeeping is branch-free or clearly cheaper than the work it replaces.
RESULT v2.2c (branch-free movers, 19:50): exact (oracle 0, corpus 0). PGO 39,971 -> 40,217 (+0.61%, 3/3, spread <15); plain -0.2%.
Counters per step (2 pairs agree): mispredicts -59 (-3.5%), instructions +1.6K (+0.55%), DSB misses +4.4%, L1i +1.3%, cycles -0.64%.
KEPT (lib 93e320f0). Mispredict removal worked as designed; instruction pricing was wrong (bookkeeping +1.6K net, predicted -1K).
| v2.2c movers, branch-free bookkeeping | B2 | +1.3% | +0.61% PGO | mispredicts as predicted; instructions under-priced |
RESULT v2.3a (branch-free box gather + nh_objcat tables, 20:18): exact (TAB/MOVERS/DMONSFREE/OBJCAT oracles 0, corpus 0).
PGO 40,228 -> 41,169 (+2.34%, 3/3); plain +2.6%. Counters per step: mispredicts -116 (-7.1%), instructions +0.35%, L1d misses +3%,
cycles -2.1%. KEPT (lib b974a867).
| v2.3a gather cell selection by SIMD category compare | B1 | (no number written; census 6.3% of mispredicts) | +2.34% PGO | variable-trip cell loop was the mispredict source |
RESULT v2.3b (window table decode + fixed 9-slot branch-free selection, 20:28): exact (oracles 0, 128-game hash) but plain
37,424 -> 35,755 (-4.5%, 2/2 reps); stage stopped, REVERTED (rebuilt lib byte-identical to build_v23a). Unpriced: fixed width does
9 slots per move where the mean is 2.56 candidates (~+11K instructions/step) for ~8% of mispredicts.
BRANCH-FREE BREAK-EVEN (from v2.2c/v2.3a/v2.3b): a mispredict costs ~15-20 cycles = ~35-45 instructions at IPC 2.2. Price every
branch-free rewrite as extra instructions per mispredict removed: gather ~9 (+2.3%), movers ~29 (+0.6%), fixed-width selection ~85
(-4.5%). Build only well under ~30; fixed-width code must be sized to the typical count, not the maximum.
PREDICTION v2.3c (selection as SIMD reduction, B1/B3, 20:58): plain window + appr != 0 (~85% of fast moves) loses the candidate list
and the per-candidate loop: ~64 -> ~50 instructions per move (-~1K/step) and the track test, list loop and selection loop exits
(~9% of mispredicts, ~125/step) leave except the on-track draw loop (~20/step) -> ~-100 mispredicts/step -> +1.6% (range +1.0..+2.2%).
Price: negative extra instructions per mispredict removed.
RESULT v2.3c (selection SIMD reduction, 21:16): exact (SEL oracle 0 over every reduction, corpus 0). PGO 41,136 -> 41,658 (+1.27%,
3/3, spread <60); plain +0.4%. Prediction +1.6% (1.0-2.2) -> inside. KEPT (lib 5c2a10ff), counters pending.
v2.3c counters (2 pairs agree): instructions -2.0K/step (-0.62%), mispredicts -74/step (-4.8%), cycles -1.27%. Priced -1K / -100.
| v2.3c selection SIMD reduction | B1/B3 | +1.6% | +1.27% PGO | fewer instructions AND fewer mispredicts: the right shape |
PACKER PB (dirty-row glyph scan with masks, 21:30): exact (hashes equal) but -0.76% (clean reps 2-3: A 43,878/43,861 vs B
43,555/43,520). Mispriced: the scan runs ~460 cells per step (924 instructions/step on the loop header alone), not ~100; masks add
~12 instructions per cell = ~5.5K/step for ~15 mispredicts = ~370 per mispredict. RULE: executions per step come from callgrind
line counts BEFORE pricing, never from intuition. PA + PC retested alone (replay_pkC).
RESULT v2.3d (small batch: status-word OR + eligibility AND, far-display single tests, fill_obs inventory branch-free, window NODIAG
mask + single diagonal-door test; 21:42): exact (oracles 0, corpus 0). PGO 41,609 -> 42,066 (+1.10%, 3/3); plain +0.35%. KEPT (5fab4df2).
RESULT v2.3e (could-see scan reuse, 22:20): exact (VCS oracle 0 over 835,676 reuses; 31.1% of scans reused = the light-only share;
corpus 0). PGO 42,079 -> 42,186 (+0.27%, 3/3); plain +0.95%. Counters: instructions -0.93%, mispredicts -1.2%, cycles -0.3%. KEPT
(dd304607). Prediction +1.0..1.3% -> under: the reused scans were the cheaper ones (light-only recalcs mostly happen standing still,
with short spans), so 31% of scans was less than 31% of scan cycles.
ALL-CORE (21:51, 2048 games, 24 pinned workers, warm 8192 / measure 2048, current packer header): zero-latency landed 608K -> v2.3c
800K (+31.5%), v2.3d 797K (-0.4% vs v2.3c: +1.75% instructions cost more on E-cores than -4.6% mispredicts saves); 350 us round trip
landed 466K -> v2.3d 556K (+19.4%). Single-P-core gains do not transfer 1:1: check E-core (cpu 16) for branch-free items.
RESULT v2.3f (branch-free Bresenham steps, 22:46): exact (corpus 0). PGO 42,239 -> 42,410 (+0.40%, 3/3); counters mispredicts -3.5%,
instructions +0.42%, cycles -0.5%. KEPT (d3ec2398). SMT (22:48): 32 vs 24 workers +5.6% zero latency, +3.1% at 350 us. Trainer pool
harness zero latency 575K vs hybrid bound 792K. Plan: TWO_X_PLAN.md.
STEP 0 (build target, 23:35): exact (gates 5/5, corpus 0 both). See the table printed in the session; x86-64-v3 is the better level.

CALIBRATION 2026-10-16 (overnight + morning, 15 exact items measured):
- Not additive: five items with individual P-core gains summing to +5.0% combined to +2.6%. Decide on the combination; treat
  individual differences under ~1% as within interaction and code-layout effects.
- Guard tests lose: e6 (+0.06/-0.30), ds (-0.57/-0.55), mm (-0.26/-0.39), md (-0.21/+0.40). A data-dependent test placed in
  front of work that is already cheap either mispredicts (e6: mispredicts +2.5%) or costs about what it saves. Only remove work
  that is large per instance (>~50 instructions) or make the common path branch-free.
- Table lookups do not beat cheap arithmetic: cm (table instead of /3 and %12) lost 1.5-2.2%.
- PGO workload check: grep the profiled build for constant-divisor div/idiv inside benchmark-hot functions (mcalcmove keeps idiv
  and div in the PGO build, the plain -O3 build multiplies); a mismatched profile compiles hot code for size.
- E-core gains run at roughly a third of P-core gains for S1 instruction removal (combination +2.6% P, +0.9% E).
- 2026-10-16 offline-bench calibration (S1a k4 port): the bench predicted the instruction cut exactly (-138 per fast move, in-engine
  -15.9K per step = -5.2%) but in-engine cycles fell only 1.2-1.4% (bench predicted ~5-6%) because k4's data-dependent early exits
  (no candidate / one candidate / one remaining cell) added +45 mispredicts per step (+3.5%) inside the engine, where the branch history
  is shared with everything else. Offline timing flatters data-dependent branches. Rule: kernels destined for the engine stay
  branch-free except where the original already branches on the same data (draw loops); always run hw counters on the port.
- 2026-10-16 COST MODEL (P-core, least squares over 19 paired counter A/Bs, hw_*.log: overnight ov*, morning m*, S1 k4/k4b/fl/k4cfl):
  d_cycles = 0.19 x d_instructions + 26.6 x d_mispredicts + 1.7 x d_dsb_misses (80% bootstrap: 0.15-0.24 / 22-30 / 1.1-2.8;
  R2 0.70, rms 641 cycles = 0.5% of a step). Exchange rate: one mispredict ~ 140 instructions ~ 15 DSB misses. At ~1,280
  mispredicts per step, mispredicts are ~27% of step cycles. Predict a change with this model before building; a single A/B
  sits within +-0.5% of it (mb2: model +0.1%, measured +1.1-1.4% after 2 reps -- the model is a floor for miss removals).
- Branch removal: the miss often moves to the next branch that tests the same fact (k4b; mb2's diagonal guard -20.6 per step,
  +12 at the three branches after it). The compiler may also re-split a bitwise test into branches (mb leprechaun test). Profile
  per site after every batch (gold/compare.py) and drop items whose site did not move.
- Harness landmines (2026-10-16): the replay obs= hash covers the final observation only, NOT the action mask; packer/mask
  changes need the per-step mask hash (nethack-s2-packer-20261016/replay_s2.c, MASKHASH=1, ZT on and off). The single-core A/B
  harness replay_sched6 (2026-10-12) carries a pre-C2 packer, the box harness replay_pkA carries headers_p: engine A/Bs are fair
  (same harness both sides) but "share of step" numbers and any packer census must name the header they ran with.
- No side work during timing, not even on idle E-cores: an 8-game replay + compiles on cpu 31 (E-core cluster 28-31) during
  mb3's P-core A/B on cpu 2 cost that rep 9% (41.9K vs 46.2K); likely the shared ring clock dropping while E-cores run.
