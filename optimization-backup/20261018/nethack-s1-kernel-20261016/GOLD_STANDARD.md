# The monster subsystem as the gold standard (S1, 2026-10-16)

DRAFT: numbers marked (pending) land with mb3.

## What S1 is
Monster AI per agent step: movemon passes, eligibility, the fast turn (dispatch, entry, object search, movement window +
selection, execution, post-move), the slow path (original m_move / mfndpos), per-turn upkeep (mcalcdistress, mcalcmove) and
the RNG refills its draws cause. In the mature corpus an agent step is ~7 game turns and 115 fast monster moves; 93.5% of fast
moves are far from the hero (dist2 > 64).

## The loop
1. Boundary + trace: the slice's inputs and outputs made explicit; a KTRACE build records them with every draw (kt16.bin).
2. Offline kernel bench: transcription first, then rewrites, each bit-exact on every decision and every rn2. It measures the
   floor before the engine is touched (window+selection: 440 -> 236 instr/decision, 24 -> 11.8 ns).
3. Gold profile of a -g PGO twin (gold/profile.sh): callgrind per instruction (exact instructions per phase and line, callees
   included), perf rec1 (cycles + branch misses by phase), rec3 PEBS (precise misses per branch), rec2 (DSB / L1i misses).
   gold/score.py prints the scoreboard, gold/compare.py and gold/linediff.py diff two profiles (sites keyed by source text).
4. Classify every top site (rules below), write the batch, predict its effect from the profile (instructions at the measured
   IPC, ~20 cycles per mispredict) and log the prediction before building.
5. Exactness: CG oracle build (a shadow check per rewrite), 5 gates, 16,777,216-decision corpus, 8- and 128-game hashes.
6. Timing: P-core x3, E-core x2, early windows, whole box (>= 4 interleaved reps decide); keep only what pays >= half its
   prediction.
7. Profile the result against the base, per site: a removed miss that reappears downstream, or a change that moved compiler
   decisions (inlining), is reverted.

## Rules the monster work established
| rule | evidence |
|---|---|
| The bench predicts instructions exactly and flatters data-dependent branches | k4: -5.2% instructions as predicted, +3.5% misses in the engine |
| Removing a branch does not remove its surprise: the miss moves to the next branch on the same fact | k4b worse than k4; mb2 diagonal guard -20.6, +12 at the three branches after it |
| Put never-true facts first; remove only surprises nothing downstream re-tests | k4c: shortsighted flag first, -17 misses/step, P +1.4% |
| Evaluate eagerly only terms that are branch-free and cheap themselves | mb mcalcdistress: eager liquid test +30 instr/fast move, upkeep misses up |
| Fixed trip counts pay only when the range is almost always full | mb search gather (11 columns always): +30 instr/fast move for -18 misses/step |
| The compiler may turn a bitwise test back into two branches; check the site after the build | leprechaun test 12.5 -> 13.3 misses/step as a bitwise expression |
| Small edits flip PGO inlining of big functions; check prologue lines after every change | dochug inlined into dochugw in k4cfl, not in k4 or mb2: +20 instr/fast move |
| Level-wide facts hoisted to the pass turn per-candidate loops into masks | long-worm flag: worm loop -10.2 misses/step, worm_cross calls gone |
| Loop exits with data-dependent trip counts are the main inherent misses | track loop 27.5, reservoir 11.5, movers loop ~20 per step |
| A test in front of cheap work loses; a table replacing cheap arithmetic loses | e6, cm, ds/md/mm/to (morning queue) |
| Gains do not add; judge combinations | morning combination, mb -> mb2 -> mb3 |
| Noise floors: PGO layout +-1%/build, box needs >= 4 reps, per-site precise misses +-4/step, per-phase +-10/step | fl/k4cfl box 2-rep vs 4-rep; untouched phases in mb2 |
| Nothing else runs during timing, E-cores included | mb3 P rep 2 lost 9% to side work on cpu 31 (ring clock) |

## What a cycle buys: the cost model
Least squares over 19 paired counter A/Bs on the P-core (every hw_pair run since the overnight queue):
cycles = 0.19 x instructions + 26.6 x mispredicts + 1.7 x DSB misses (80% bootstrap 0.15-0.24 / 22-30 / 1.1-2.8, R2 0.70,
rms 0.5% of a step). One mispredict costs as much as ~140 instructions. At ~1,280 mispredicts per step, mispredicts are ~27% of
all step cycles; the monster subsystem's ~620 are ~13%. Every item below is priced with this model before it is built.

## Where the mispredicts are (precise PEBS, current best, per agent step)
| pool | misses/step | share of step cycles (model) |
|---|---:|---:|
| monster subsystem (S1) | 641 | ~14% |
| observation packer, nethack_pack_obs (S2) | 211 | ~4.5% |
| vision (S3) | 119 | ~2.5% |
| display (S3) | 39 | ~0.8% |
| nle.c obs side (S2) | 27 | ~0.6% |
| libc (strstr, memmove, memset, printf) | 47 | ~1% |
| everything else | ~194 | ~4% |
CAVEAT: the A/B harness (replay_sched6, 2026-10-12) carries the packer from before the landed C2 mask header. Its hottest branch
(nethack.h:247, the per-slot class test, 56.5 misses/step) is gone in the candidate packer headers_p (P4, 2026-10-15: the slot
predicate as per-slot bitmasks; re-derived independently here as s2/pk1 -- identical structure, mask hash and shadow oracle exact),
so the packer pool above overstates the current packer. S2 needs a fresh gold profile on headers_pk2 before any new work.

## Ledger: S1 changes on 2026-10-16 (all exact; P/E = rot16 mature single core, box = 24 workers)
| change | what | predicted | measured | kept |
|---|---|---|---|---|
| k4 | window+selection kernel from the offline bench (SIMD track bits, early exits) | bench: -5.2% instr, ~5-6% P | instr -5.2% exactly; misses +3.5%; P +1.26%, E +1.09%, box +1.93% | yes |
| k4b | k4 made branch-free | fewer misses | misses still +2.7%, P +0.42% (worse than k4) | no |
| fl | far-lane batch (out-of-range distfleeck before the move, distance-first should_see, boulder pile bit) | small | P +0.41%, E +0.82%, box +0.80% | yes |
| k4c | never-true shortsighted flag tested first | ~-17 misses/step | misses -31/step (-2.4%), P +1.39%, E +0.73%, box +0.49% (4 reps) | yes |
| mb | 9 rewrites at the top PEBS sites | ~-110 misses/step if none moved | P rep 1 -0.04%; profile: gather and mcalcdistress items +30 instr/fast move each | stopped |
| mb2 | mb without those two, cheaper worm flag | model +0.1% (-39 misses, +41 instr/fast move) | P +1.23% (3/3 reps), E +0.47%, early +0.41/+0.91%, box +0.57% (2/2 reps) | yes (interim best) |
| mb3 | mb2 minus the four rewrites whose sites did not move (dochugw, leprechaun, track test, reservoir) | model +0.6% | P +0.10% (2 clean reps), E +0.36%, early -0.13/-0.14%, box +0.56% (2/2) | layout study decides |
| sl | sleeping monsters out of sight leave dochug() before the slow prefix (11.3 such calls per step) | model +0.2..+0.5% | P -0.13% (3/3 reps negative), E -0.39% (2/2) | no |
| mb4 | door rules of the window as masks, leprechaun test laundered into one branch (on mb3) | model +0.3..+0.6% | P +0.40% (3/3: +0.35..+0.44), E -0.13% (2/2), box +0.03% (x4) | no |
| dw | pickless dwarves on the fast path (on mb2): can_tunnel rules, m_digweapon_check, mdig_tunnel | +0.3..+0.6% P | P -0.08%, E +0.57%, early -0.46/-0.57%, box unusable (base outlier) | no |
| hd | hidden (mundetected) monsters on the fast path (on mb2): the exclusion was conservative | +0.1..+0.4% P | P +0.64%, E +1.32%, early +0.05/+0.80%, box +0.75% | **yes: new best** |
| rng | ISAAC64 one step per draw instead of 256-value batches | +1..+2.5% P | P -2.38%, E -2.00%, box -4.46% | no |
| dg | dochugw dispatches eligible monsters straight to dochug_fast (on mb2) | +0.2..+0.4% | P -0.06%, E +1.03%, box -0.49% | no |
| (bench) | 4-way interleaved ISAAC64 refills, offline | the refill was thought latency bound | 1.16x P / 1.29x E: not worth a harness API | dropped before building |
| fe | fleeing monsters on the fast path: the two fleeing-only prefix draws replayed in order (on mb2+hd) | +0.1..+0.3% P | P +0.54% (3/3), E +0.30% (2/2), box 2 reps split (noise) | yes |
| eg+ds | outside S1, discarded or repeated work: tty cursor sprintf skipped when tty output is off; getobj word tests once per call + insertion sort; autosearch exits when no hidden door, corridor or trap is adjacent | +0.8..+1.6% | P +1.84%, E +1.70%, early +0.80/+1.37%, box +0.89% | **yes** |

## Who takes the slow path (CG census, 16 mature games, per agent step; ~100 monster moves per step, 82% fast)
| reason | moves/step | note |
|---|---:|---|
| asleep | 11.3 | out of sight these now leave dochug() at once (sl, A/B queued); in sight they keep disturb()'s draws |
| hiding (mundetected) | 2.6 | 99% of the status exclusions; hides_under monsters under objects |
| species excluded | 1.9 | dwarf 90% (tunnelers with picks), then shrieker, rock piercer, rock mole, black unicorn |
| shopkeeper/priest/guard/Wizard/long worm | 1.0 | |
| fleeing | 0.46 | |
| tame / adjacent to the hero / hero state | 0.35 | |
So the slow path's ~7% of step cycles is mostly dwarves (full moves with digging) and hiders; carrying either onto the fast path is
the next structural S1 item (each needs its own semantic port and oracle, like the window kernel).

## Provable floors (what "optimal" can mean here)
Draw-dependent branches: a branch on a fresh uniform draw rn2(n) is independent of all history, so no predictor beats
min(p, 1 - p) = 1/n misses per evaluation. From kt16.bin (755,291 traced fast moves, floor/window_draws.py): the movement window
+ selection takes 0.99 draws per fast move; its draw floor is 0.140 misses per fast move = 16.2 per agent step (random movers,
appr 0, 8.9% of moves, carry 1.02 each; approachers 0.045). Measured in that slice: ~150 per step (precise, mb2). So ~90% of the
window's misses sit on game-state branches (candidate presence, loop trip counts, doors), which have no such floor: removable in
principle, at an instruction price the cost model sets (one miss ~ 140 instructions). The window is at its instruction floor
(bench) but nowhere near its miss floor.

## Layout control (2026-10-16 13:00)
k4cfl, mb2 and mb3 each built at -falign-functions default/32/64 (9 exact builds, interleaved P-core timing): alignment moves a
build by at most 0.25%, and mb2's lead over mb3 holds at every alignment (0.8-1.1 points). So mb2's P-core gain is not
function-alignment luck; the four rewrites mb3 dropped carry it although their own PEBS sites did not move. Unexplained: the
mechanism is outside per-site miss counts (block layout or predictor aliasing are candidates). Box x4: mb3 876.5K, mb4 876.8K,
mb2 879.3K. mb4 (door masks, laundered leprechaun test) rejected: P +0.40%, E -0.13%, box +0.03%.

## S1-wide draw floor (floor/drawsite.sh + sites.py, 16 mature games x 512 steps)
568 draws per agent step come from the monster files. Branches on fresh draws, as the code is written, force at least ~20-25
misses per step in total: reservoir pick 8.1, track rejections 4.8, set_apparxy displacement ~2-7, random approach 1.3, hiding,
peaceful wandering and the rest ~2. 373 of the 568 draws force nothing: mcalcmove's speed rounding (198 per step, compiled
branch-free) and the two discarded distfleeck rn2(5) draws of the far lane (175 per step, required for exactness only).
Measured S1 misses are ~600 per step, so at least 95% sit on game-state branches with no information-theoretic floor.

## Clean scope (callgrind inclusive, mb2)
movemon() inclusive 59.3% of all instructions, mcalcdistress() 3.9%, the inlined mcalcmove loop ~1.5%, plus the RNG refills its
draws trigger (92% of all draws are monster draws): ~67% of instructions. Cycles and misses under this scope need perf.
