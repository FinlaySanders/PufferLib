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
~4.5% fewer instructions per step on the MATURE benchmark (a young-game callgrind run showed only -0.4%: floors fill with objects).
Why above the prediction: the duplicate tests priced only the gather and the interest test; the per-object loop overhead (bounds,
m_at, pool checks) and the fallback cursor path (boxes with > 16 objects scan the floor-object index) were not duplicated, and both
shrink with the filter. Duplicate tests are LOWER bounds: they miss fallback paths and per-iteration overhead outside the copied code.
| item | mechanism | predicted | measured | why |
|---|---|---:|---:|---|
| M2 object categories | a + f (no-effect skip via maintained summary) | +2.8% | +3.8% PGO | unpriced loop overhead and cursor fallback also removed |

THE WASTE CENSUS (now step 1b of MAP): for every hot loop, scan or repeated call, count
  (1) executions per agent step, (2) executions whose result changes state or outcome ("effective"), (3) whether the ineffective
  ones can be recognised in advance from a summary kept at the writers (per cell, per monster, per level), (4) fallback paths taken.
High ineffective fraction x causal cost (duplicate test, a lower bound) = the candidate list. Always on the mature benchmark.
