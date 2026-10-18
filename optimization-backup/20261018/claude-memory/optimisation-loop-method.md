---
name: optimisation-loop-method
description: The six-step loop for engine speed work (map by situation, causal bound by duplication, explain from current source, predict, build+verify on PGO, calibrate); adopted after attribution-based estimates failed
metadata:
  type: feedback
---

User asked (2026-10-15) for "a formula for finding and improving things" after fast-move milestone 1 predicted +3% and delivered
+0.4% (one of three items positive). Method lives in experiments/nethack-headroom-20261015/METHOD.md: MAP (top-down + PRECISE :pp
samples + event census, on the PGO build) -> BOUND (attribution only says where to look; causal bound = slowdown when the region's work
runs twice, exact) -> EXPLAIN (mechanism from the current source; exactness argument with every writer) -> PREDICT (written, with
basis) -> BUILD+VERIFY (gates, interleaved PGO A/B, keep only if >= half the prediction) -> CALIBRATE (prediction vs result table).

**Why:** imprecise per-line samples put mispredict cost on the line after the branch, and sampled cycles are waiting time, not
removable cost; whole-call removals capture, line-level rewrites predicted from attribution did not.
**How to apply:** never quote an SPS estimate from attribution shares; get a causal or census-backed number first. See
[[nethack-engine-scaling-program]], [[clear-question-before-build]].
2026-10-15 18:00: fast-move M2 (object-interest categories) predicted +2.8% by census x duplicate-test cost, delivered +3.8% PGO exact;
the gain was fewer instructions on MATURE games (IPC slightly worse). Added the WASTE CENSUS to MAP: per hot loop/scan, executions,
effective executions, can the ineffective ones be recognised from a summary kept at the writers, fallback paths. Duplicate tests are
lower bounds (miss fallbacks and per-iteration overhead outside the copied code).
2026-10-15 18:10 correction: the -0.4% callgrind run was NOT young games (25.2K vs 27.6K turns); its 8 games are less cluttered
(M2 removed 16 search iterations/step there vs 47 on the 128-game benchmark). Never use the 8-game callgrind workload to size a gain.
M2's extra likely came from the cursor fallback (4.9% of searches, 38% of iterations + whole-level index scan; split unmeasured), which no duplicate
test covered. Benchmark regime: user chose MATURE games (4B s705 corpus) as the standard; early windows give smaller gains.
2026-10-15 19:10 waste census #1: v2.2a dmonsfree skip predicted +1.5% -> +1.53% PGO (KEPT, lib e72a82f8); v2.2b movers array predicted
+1.3% -> -1.24% (exact, REVERTED): skipped visits were ~free, rebuild/compaction added data-dependent branches (+25 mispredicts/step).
Rule: price one skipped execution and the bookkeeping per saving BEFORE building; bookkeeping must be branch-free or clearly cheaper.
User asked "are we close to a ceiling" -> answer: cheap waste nearly exhausted (each remaining no-op routine <=1.5%), CPU far from
saturated (IPC ~2.2, 1/3 slots retire), floor never measured -> recommended a speed-of-light (essential work) measurement next.
2026-10-16 calibration (15 exact items): gains are NOT additive (item sum +5.0%, combination +2.6%) -> decide on the combination; guard
tests in front of cheap work LOSE (e6/ds/mm/md all negative: the test mispredicts or costs what it saves); a table replacing cheap
arithmetic lost 1.5-2%; check the PGO profile matches the benchmark (size-optimised hot code = div/idiv by constants in hot functions).
