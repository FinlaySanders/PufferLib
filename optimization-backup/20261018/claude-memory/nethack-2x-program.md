---
name: nethack-2x-program
description: "User's 2026-10-15 goal of another 2x env speed; plan TWO_X_PLAN.md with per-subsystem budget, Phase 0 de-risking, gates; SMT only +5%, trainer pool collects 73% of env bound"
metadata:
  node_type: memory
  type: project
  originSessionId: 6445c370-8cc3-4880-b660-5f83a21b200b
  modified: 2026-10-15T22:49:55.955Z
---

2026-10-15 23:00 the user expects another 2x on top of the exact engine work and asked for "a clearer vision". Plan lives in
/puffertank/experiments/nethack-headroom-20261015/TWO_X_PLAN.md (budget table, Phase 0, milestones, stop conditions, rules).

State at drafting: v2.3f PGO 42.4K rot16 per P-core (+35.9% vs landed 31.2K); whole box zero-latency env bound ~800K (landed 608K),
350 us round trip 556K (hybrid harness). Step = 135K cycles, 321K instructions, ~1,330 mispredicts; monster turn 51% of cycles,
observation 12%, vision+display 10%, turn bookkeeping 6.5%, RNG 4.3%, libc 4.2%.

Measured box levers: P-core hyperthreads (32 vs 24 workers) only +5.6% / +3.1% -- not a 2x lever. Trainer pool harness at zero latency
575K vs 792K bound (pool collects ~73%). Hybrid scheduler is NOT counted: trainer +2.7-3.8% at 5M, -9.5% at 15M (user corrected me for
quoting the harness +11%).

**Why:** user wants the fastest exact NetHack for training; 2x per core needs ~50% fewer cycles = every budget line landing plus a
deeper monster-turn kernel. **How to apply:** run Phase 0 first (fresh MAP with per-function uop-cache coverage, speed-of-light floor,
one kernel-v4 slice) and judge by the plan's gates; price every change from callgrind counts; check P-core, E-core and whole box.
Related: [[optimisation-loop-method]], [[nethack-engine-scaling-program]].
2026-10-15 23:45 v2 RESTRUCTURE (user: "doing subsystems one at a time", "work out how best"): subsystems S1 monster AI ~53% of cycles,
S2 observation ~15%, S3 vision+display ~10%, S4 turn loop+hero ~9%, S5 RNG 4.5%, S6 libc 4.4%; plus build target. Method per
subsystem: boundary -> trace -> OFFLINE KERNEL BENCH (bit-exact vs trace, cycles/call = measured floor) -> gather/apply -> shadow
oracle -> switch+gates (P+E cores, whole box >= 4 reps) -> land. S1a fast monster turn (CORRECTED 00:10): ~1,450
instr, ~500 cycles, IPC ~2.9 = not stall-bound, ~3x the needed work (kernel budget ~490 instr); essential ~200 instr (~70-100 cyc floor). Found: engine built for baseline x86-64 (popcount =
libgcc call, ~33 instr/move); step 0 = -march=x86-64-v2/v3 PGO A/B (stage_march.sh running). Docs: TWO_X_PLAN.md, S1A_BOUNDARY.md.
E-core A/B: v2.3d/e/f all positive on E-core too (all-core runs vary up to 2%: use >= 4 reps there).
2026-10-15 23:35 OVERNIGHT QUEUE (user: "~10 hours, gather info + try things"): overnight/run.sh (serial; waits for stage_march
MARCH_DONE) + run2.sh appendix. A: counter atlas first (P-core memory record, topdown L3/L4, E-core record/topdown/memory; host perf
server ends ~02:11 UTC). B: exact experiments in own source copies engines/ov_<name> vs v2.3f PGO base (P 3 reps, E 2 reps): e1
(fixed 4-entry track loop + per-bit j-masks), v3hard (x86-64-v3 + hardening flags off), e6 (skip no-op second set_apparxy), native,
hard, v3e1e6; packer PA+PC. C: callgrind atlas with cache/branch sim, 4 game-age windows, rotation sweep, core-set scaling, S1a trace
(env 0), CG census. D: whole-box 4-rep scoreboard. Results: overnight/OVERNIGHT_RESULTS.md, AB.txt, LOG.txt. Step 0 so far: x86-64-v3
+2.2% P-core, ~+1.6% E-core, exact (corpus 0).
SELF-WAKE (user 23:40): when the overnight queue finishes (COUNTERS_DONE in overnight/LOG.txt, or a 9.5 h deadline ~09:10 UTC), read
overnight/OVERNIGHT_RESULTS.md, make keep/revert calls (exact + positive on P and E cores), then queue ANOTHER 5-6 HOURS of work based on
the results (same serial-queue pattern, own source copies, gates before timing, perf server alive to ~11:34 UTC).
2026-10-16 00:45 MORNING QUEUE PREPARED (text-only work while overnight ran; no CPU use beyond 1-core syntax checks on cpu 30):
/puffertank/experiments/nethack-headroom-20261015/morning/ = patch_{elig,win,fo,sc,cm,mi}.py + run.sh (BASE_PATCHES/BASE_FLAGS/
BASE_REUSE/EXPS env) + summarize.py. Launch after reading OVERNIGHT_RESULTS.md: e.g. BASE_PATCHES="$O/patch_e1.py $O/patch_e6.py"
BASE_FLAGS="-march=x86-64-v3 <HARD>" nohup morning/run.sh. Overnight so far: e1 exact, P +0.79%, E +0.7%. Landmine: the TWO
dochug paths both contain find_offensive/castmu text -> restrict edits to the dochug_fast region (a=index('\ndochug_fast(mtmp)\n')).
2026-10-16 02:46 OVERNIGHT DONE (TWO_X_PLAN.md "Overnight results"): KEEP e1 (+0.79/+0.63) and x86-64-v3+hardening off (+2.16/+2.36,
box +2.8%); REVERT e6 (E -0.30%, mispredicts +2.5%: a new data-dependent test costs more than the cheap work it skips); REJECT native.
Regime + turns facts: early steps 144K instr vs mature ~330K; ~7 game turns per agent step in the mature corpus -> per-turn work
(timeouts, mcalcdistress, mcalcmove loop, autosearch) matters. 02:48 MORNING QUEUE LAUNCHED (morning/run.sh + run_part2.sh; waiter
b1ae39b5t wakes on MORNING_DONE, deadline 8 h). Part 2 = ds/to/md/mm per-turn items.
2026-10-16 06:41 MORNING DONE: v2.4a = v2.3f+e1+elig+win+fo+sc+mi, x86-64-v3+hardening off, LANDED in mt2/source (lib engines/mb_all,
70b95add): P 44.4K (+2.6% vs morning base, +42% vs landed 31.2K), E +0.9%, box 834K (+2.3%), pool +0.9%/+0.2%, early +1.0%/+2.1%.
REJECTED: cm (-1.45/-2.24), ds, md, mm, to (0 in combination). LESSONS: individual gains don't add (judge combos); new tests in front of
cheap per-turn work lose; PGO profile workload (Sept score/depth) mismatches the mature corpus -> benchmark-hot code size-optimised
(mcalcmove idiv/div). 07:00 pgow/ experiment queued (replay_pgo = harness copy with SCHED_SLOT_OFF; build_pgo_pw.py PW_WORKLOAD).
2026-10-16 08:07 SESSION FINAL: PGO hotness lever = --param=hot-bb-count-ws-permille=999 (+1.1% box, E +2.1%) + -fprofile-partial-training
(+0.66% box); 1000 null; profile WORKLOAD change null. Final engine engines/pw_h999pt (811a7ac2): P 44,918 (+6.0% vs v2.3f, +43.9% vs
landed), E 30,160, box 850K (+7.6%). Preserved LOCAL commits (not pushed): fast-nle backup 1c0656e47 (v2.4a source), pufferlib backup
e4c6c0b3 (docs/queues/patches; preserve_20261016.py). Open: live 1B seed under gdb before landing; trainer build flag adoption (handoff).
Honest 2x status in TWO_X_PLAN.md: micro route ~5%/night; 2x needs S1 kernel + S2 + S3 rewrites; pool gains < box gains.
2026-10-16 09:20 S1a OFFLINE BENCH (experiments/nethack-s1-kernel-20261016/REPORT.md): KTRACE build (patch_ktrace.py) + kt16.bin
(755K fast moves, 16 games) + bench.c (ref/k1/k2/k3 all bit-exact incl. every draw). Window+selection: in-engine ~340 instr/fast move;
best exact kernel ~280 (-18% instr, ~-30% time offline: P 16.5 vs 24 ns, E 30 vs 42 ns); instruction-bound (IPC 3.8, 1.3 mispredicts).
FINDING: the plan's "~200 essential instr per turn / ~500-instr turn" was too optimistic; realistic exact turn ~900-1,000 on today's
layout (S1 -25-30% = ~10-12% of step). Bigger cuts need kernel-native layout (per-cell flag bytes, relative track bits) kept at writers.
2026-10-16 10:05 S1a follow-up: k4 (SIMD track bits + drop always-true hero-distance test, same layout) = 11.8 ns vs 24 ns ref
(P), 26 vs 42 (E), exact; flag-byte layout (k5) does NOT pay. Phase split (share of step cycles): window+selection 11.8%, search 6.0%,
entry 5.0%, dispatch 3.1%, post-move 3.1%, elig 1.6%, exec 0.7%. Offline transcription = in-engine time (bench faithful). Port k4 ->
~5-6% P-core step. Tools: experiments/nethack-s1-kernel-20261016/phase/phases.py (callgrind --dump-instr + perf, innermost
monmove.c frame in range). Callgrind --dump-instr addresses are file-relative (no base offset).
2026-10-16 10:05 S1a PORTS: k4 (exact) P +1.26% E +1.09% box +1.93% -- bench predicted the instruction cut exactly (-5.2%) but
mispredicts +3.5% ate most of it; k4b branch-free WORSE (+0.42%, mispredicts still +2.7%: cause not the early exits); fl far-lane
batch on k4 (exact) +0.41% P / +0.82% E / +0.80% box. NET P 45.7K, E 30.7K, box 869K (engines pk_fl). Next: per-line branch-miss
attribution of k4 vs base (brmiss/compare.py, -g twins brg_base/brg_k4). Landmine re-hit: pkill -f with the pattern in my own
command line killed my shell (exit 144) -- kill by PID only.
2026-10-16 10:40 NEW BEST engines/pk_k4cfl (v2.4a + k4c + fl): P 46.3K (+9.2% vs v2.3f, +48% vs landed), E 30.9K, box 871.5K (4-rep).
Branch-miss attribution found the never-true shortsighted override tested appr == 1 first: ~17 mispredicts/step in base AND k4 (fixed by
testing the level flag first, k4c: mispredicts -2.4%, P +1.4%). Box needs >= 4 interleaved reps (2-rep box said -0.87%, 4-rep +0.49%).
2026-10-16 11:55 MISPREDICT BATCH (user: "Do the mispredict batch... monsters as our gold standard... predictions, instructions
etc absolutely minimised"): mb (9 rewrites at top PEBS sites) neutral -- fixed-trip search gather and eager mcalcdistress liquid test
each +30 instr/fast move. mb2 (exact) = NEW BEST engines/pk_k4cflmb2: P 46,805 (+1.23% vs k4cfl), E +0.47%, box ~879K (+0.57%).
COST MODEL (19 counter A/Bs, METHOD.md): cycles = 0.19 instr + 26.6 mispredicts + 1.7 DSB misses; 1 miss ~ 140 instr; misses ~27%
of step cycles. Model said mb2 +0.1%, measured +1.2% (late-resolving guard or dochug going out of line; ni A/B queued).
Biggest miss pool outside S1: nethack_pack_obs 211/step (nethack.h:247 verb x class test 56.5) = next target after S1.
Tools: gold/profile.sh, score.py (JSON), compare.py, linediff.py, series.py; write-up experiments/nethack-s1-kernel-20261016/
GOLD_STANDARD.md. Perf server ended 11:34 (12 h lifetime from 23:34); needs a restart for PEBS. Never edit a running driver
script (bash reads it incrementally) -- copy to a new name (run3.sh).
LANDMINE 2026-10-16: replay obs= hash does NOT cover the action mask (use s2 replay_s2.c MASKHASH=1); replay_sched6 = pre-C2
packer (Oct 12), replay_pkA (box) = headers_p (P4 bitmask slot mask). Packer frontier = monster-turn-plan headers_p / headroom
headers_pk2 (not landed; trainer has C2). Check which header a harness carries before any S2 claim (I re-derived P4 as s2/pk1).
2026-10-16 19:18 NEW BEST engines/pk_best1 = v2.4a + patches k4c fl mb2 hd fe em gs ds (experiments/nethack-s1-kernel-20261016/port,
all exact): P 48.2K (+4.1% vs k4cfl, +54% vs landed 31.2K), E 32.2K, box 908.6K (x4; +4.6% vs k4cfl, +49% vs landed 608K).
Kept: hd (hidden monsters on the fast path), fe (fleeing: two prefix draws replayed), em (tty cursor sprintf skipped when tty
output is off), gs (getobj word tests hoisted + insertion sort), ds (autosearch exits with no hidden door/corridor/trap adjacent).
Rejected: sl, mb3/mb4 variants, dw (pickless dwarves: neutral), dg (dispatch move), rng (per-draw ISAAC64: -2.4%, L1 misses).
LESSON: "discarded / repeated work" (formatting nobody reads, per-item string compares, loops that cannot act) paid more per
hour than mispredict micro-work; slow-path exclusions that were only conservative (hd) paid too.
2026-10-16 20:45 NEW BEST engines/pk_best4 = best2 + ns2 + dc (best3: P +0.63, E +0.44) + xt (window kernel decides boulder/garlic/
trap windows per cell; XT_ORACLE vs mfndpos clean): P 49.6K (+2.56%, ~+2.0% real), E 32.9K (+1.68%), box ~929K (2 reps). vs landed:
P +59%, box +53%. vt (vcs2 15-entry bitmap could-see cache + tm timeout pre-check) prescreened -1.12% instr, timing as best5.
PROCESS CHANGE (user: "our search needs some more structure"; liked the ledger + per-subsystem sweeps): ledger/LEDGER.md + ledger.py
in experiments/nethack-s1-kernel-20261016 = per-subsystem instr/cycles/misp ON THE BOX HARNESS (replay_cgtp callgrind + replay_pkA
perf, packer headers_audit), floors, waste checklist (dead output / unchanged-input recompute / loops that cannot act / same pure fn
twice / special case on general code / layout / game-state mispredicts), ranked queue, prediction record. Box ledger best4: S1
46.9% cyc, packer 8.2, obs engine 7.4, vision 6.9, upkeep 6.8, RNG 5.2, display 4.7. LANDMINES: gold profiles (replay_cgt/sched6)
carry the OLD harness_cohort packer (11% cyc) -- size S2 only on the box harness; inv_strs is NULL in training (sink pointer never
set), so no string copy/doname happens; replay_s2.c asserts steps % SCHED_SEG == 0. Packer A/B infra: experiments/nethack-s2-sweep-
20261016 (build.sh <variant>, packer_ab.sh: P x3, E x2, box x4; exactness = MASKHASH=1 mask + obs hash, ZT off and on).
2026-10-16 21:30 BOX MEASUREMENT FIXED: the 4.5 s box window (2048 measured steps) was too short and under-read gains (best2->best5
+1.6% vs single-core +3.8-4.2% on the same window); 8192 measured steps (~18 s) x >=3 alternated reps reads +3.4% (sd 0.2-0.8%).
User was right that the hybrid scheduler keeps env state in L2 (box L2 miss/kinstr P 0.034, E 0.069 -- lower than single-core
0.219); the box is THERMALLY LIMITED (package mean ~91 C, max 100 C, all-core P ~3.95 GHz vs 5.7 single) -- cooling is a
hardware env-SPS lever. Never claim box effects from 2048-step windows. kshape census: 70% of fast turns fit the kernel-v2 shape.
2026-10-16 23:00 LIVE EXACTNESS FAILURE (found by measuring training): recorded-action gates (16 oracles, 5 gates, 16.7M-decision
corpus, hashes) MISSED two divergences that a learning policy triggers. 150-epoch live digest (sched_v22 live_on config, seed 901,
landed digest 31e2e3deae720ef4; per-epoch LIVE_PROOF obs hashes) bisected: v2.4a item fo (find_offensive cheap exits) diverges at
epoch 31; today's fe (fleeing monsters on the fast path) at epoch 105; v2.3f, mb_base, elig/win/sc/mi, k4..hd, em+gs exact. 48-epoch
runs change the LR schedule (epochs set total steps) -- compare only equal-epoch runs. RULE: every engine change passes the live
gate (port/run7.sh: 3 seeds x 150 epochs vs landed) before timing; c6 = tree minus fo + today's patches minus fe. Trainer has a
recorder: PUF_ACTION_RECORD=<dir> writes replay-format buf*.bin (first 128 agents per buffer) -> live corpus for offline bisection
(livecorpus/: record.sh, replay_check.sh, replay_div.c per-game/per-step obs hashes). CG oracles are not thread-safe in the
multi-threaded trainer (static scratch: VCS_ORACLE noise). PufferLib 5.0 trainer (pr693 tree) crashes at 4096 agents with horizon
128 x 4 buffers (cudaStreamEndCapture assert); 5.0 params: hidden 1024=15.6M, 512=5.1M, 256=2.2M, 128=1.4M, 64=1.1M.
2026-10-17 OVERNIGHT LOOP (experiments/nethack-s1-kernel-20261016: OVERNIGHT.md, port/LOG.txt, MORNING_REPORT.md): c7 = c6 + fo2
(find_offensive cheap exits on the CURRENT form) live-exact, base. K1-K5 micro/front-end edits all noise; bt (k4 track draws
branch-free: conditional ISAAC64 index steps + divisibility test, BT_ORACLE exact) LOST P -1.6% (always-run work > mispredicts);
clang-18 IR PGO+ThinLTO = parity (P +0.2, E -1.8) and diverges on the Sept score corpus -> dropped; phase batching (step 16 games,
then pack 16) +0.74% single-core but needs C=16 cohorts which cost -16.8% on the box -> dropped. WIN: bl = money_cnt(invent) read
from the inv_weight walk cache (~15 full inventory walks/step in update_blstats/botl; fountain coin-loss needed an invalidation):
P +1.19%, E +0.94%, box +0.40%, live-exact -> best pk_bl. Pattern that pays: repeated pure list walks in the status/obs path
(loop-exit mispredicts), not monster-turn micro-edits. Gold c7 profile: monster subsystem 54.8% of step cycles, flat (no line >1%).
Our sched_v22 trainer h512/2048 agents is GPU-bound (landed 420.6K = c7 417.7K SPS); PufferLib 5.0 trainer 2048 agents: bundled
252K -> best5 290K (h512) / 340K (h64): the 5.0 env pool caps training there, not the engine. PUF_ACTION_RECORD only works on the
per-buffer collector path (not PUF_SCHED).
2026-10-17 END-TO-END (sched_v22 trainer, 2048 agents, async): 1.1M 494K / 5.1M 415K; PufferLib 5.0 original 254K / 253K. Bottleneck at
small models = per-forward OBSERVATION COPY, not env/encoder/hot set: cudaMemcpyBatchAsync of ~370 scattered row segments costs
~5.1 us slot-thread CPU per row (median 828 us/call), 4 slot threads x ~185 rows / ~1.5 ms = ~490K. Refuted on the way: hot cap
24/32/48 null, windows/slots/batched+fused Muon all within +-7%. FIX: contiguous staging (inference ring = pinned staging, worker
copies its fresh obs into its ring position; one contiguous copy per forward), PUF_SCHED_ZERO_COPY=3, trainer copy
experiments/nethack-scheduler-20261012/trainer/source_cs (binary sched_v23cs), patch
experiments/nethack-s1-kernel-20261016/handoff/sched_contiguous_staging.patch: EXACT (150/150 per-epoch obs hashes), 1.1M 599K at
window 300 (2 reps, +21%), 5.1M 428.6K (+3%, GPU-bound). Training is batch-invariant: LIVE_PROOF hashes identical across windows/caps.
2026-10-17 12:00 DELTA OBS (PUF_SCHED_ZERO_COPY=4, binary sched_v24dl, patch handoff/sched_staging_and_delta.patch): host shadow +
changed 32-byte blocks in a pinned arena parallel to the inference ring, GPU apply kernel; EXACT (150/150 hashes, verify 0 bad rows);
344 B/row vs 5568 (16x), round trip ~390 us; but 1.1M best 603K (window 600) = staging 599K -> now GPU-bound (dashboard 100%, training
~0.36 s of 0.43 s epochs). Hot caps 24/32/adaptive null again. Write-combined staging NOT exact without sfence (and slower);
PUF_MUON_FUSED_SMALL / PUF_MUON_BATCHED are NOT bit-exact (diverge epoch 1) and no faster.
2026-10-17 14:10: async epoch = max(rollout, train); rollout alone 0.43 s vs train 0.31 s at 1.1M -> ROLLOUT critical, CPU-bound
(workers ~75% stepping at ~29.6 us/step vs harness 23.8 us at 97% util). SCHED_STATS busy_mean = SECONDS per epoch, not a fraction.
Staging race (popped ring row reused before its async H2D read) fixed in sched_v27 via release-after-forward (es_infer_release),
ring 2A+1: 5/5 exact, mode 3 ~593K (+-0.5%), mode 4 ~590K. Patch handoff/sched_staging_and_delta_v27.patch (older ones racy).
Instrumentation inside the infer-ring lock perturbs throughput badly (observer effect) - keep per-entry work outside locks.
2026-10-17 evening, 1.1M/2048 local: 672K exact (LF + NT staging + LAG_K 1.5 + FWD_POLL + FOLD/FRONT_FUSED/TABLES). Round trip CAUSES
cold steps (harness mock latency 0/300/600/1000 us = 944/751/605/469K; 14 Oct counters: rotation tax ~60% branch predictor, ~15% dcache).
Now GPU-bound by ~14 ms: training 310 ms alone -> ~388 contended (~93K train + ~79K inference kernels/epoch, kernel-count bound);
rollout 376 ms right behind. 8192 agents: mb 32K OOMs (24 GB), mb 16K 608K with steps 37 vs 29.6 us. User steering (17 Oct): big
structural ideas (kernels/sample, latency, Sebulba split, exactness bar) before more small exact wins.
2026-10-17 persistent-inference toy: PCIe mailbox floor 4.5-7.8 us; round trip = ~1.75x per-micro-batch policy compute (1 SM ~87 us naive); isolation from a full-GPU background load holds (+1.4%); LANDMINE: CUDA lazy module loading stalls all new kernel launches while a persistent kernel runs -> CUDA_MODULE_LOADING=EAGER. Code: experiments/nethack-s1-kernel-20261016/persist_toy.
2026-10-17 SM reservation probe (PUF_SM_HOG in sched_v39): idle resident block per SM (99 KB smem, 1024 threads) on 16/32/48/64 SMs -> training alone 277-278 ms = no cost (training at 1.1M is latency-bound; note training blocks can still co-reside on hogged SMs). Split toy: 8 SMs per 16-row micro-batch, 12 layers -> 45 us ping-pong, ~75-100 us under load. Recommendation to user: build the persistent inference kernel, shadow mode first.
2026-10-17 18:40 GREEN-CONTEXT PARTITION TESTED, NULL: user asked to partition the GPU without changing the forward. Feasible and
exact (0/150 digest diffs) but no gain: full partition 32 SMs 670K, 48 696K vs shared 704-712K; shorter window and delta input worse.
Forward latency 222 us with no training on 128 SMs vs 474 shared vs 477 at 48 / 611 at 32 / 1013 at 24 SMs WITH training on the rest.
CORRECTED 19:00 by the control (forward alone, sync mode): 32 SMs 353 us, 48 SMs 279 us -> training slows the forward 1.3-1.7x even on
disjoint SMs = contention through an UNSPLIT resource (dispatch front end / L2+DRAM / power-clock), not SM time. Lesson: always run the
"alone on N SMs" control before attributing partition results.
Recipe/landmines: green ctx is not exclusive (training must get its own ctx); graphs confine by CAPTURE stream; device graph launch
needs the launcher kernel inside a graph and no cuBLAS memalloc nodes; trainer slot graph's only device-launch blocker = one 2.4 MB D2D
obs memcpy node. Binaries sched_v55g/v56g (PUF_GREEN_SM, PUF_GREEN_TRAIN, PUF_DL_PROBE); results GR.txt/GT.txt in nethack-s1-kernel-20261016/trainer.
2026-10-17 19:50 ROUND TRIP ANATOMY + PREFETCH: half of the 474 us forward round trip was input H2D (slots' copies serialize on one copy
engine at ~5.5 GB/s under CPU load; duplicating them = -28% SPS). PUF_SCHED_PREFETCH=32 (sched_v58p: waiting slot threads stream ready
LF-ring rows into a device ring mirror; popper copies the rest + gather kernel) is EXACT, round trip -24% (473 -> 362 us), but SPS only
+1.6% (716.6K vs 706.0K): rollout now ~= training. NEW CEILING = training chain: one graph of ~28K kernels/epoch, 277-283 ms alone,
~360-380 ms when sharing the GPU with inference (kernels ~25% slower + gaps); GPU busy 94%. 1M needs training <= ~262 ms while sharing.
Levers to put to the user: bigger minibatch (hyper = user's call; fewer kernels), training-chain fusion, cheaper inference interference.
Tools: scratchpad attr/fwd_attr.py, copy_attr.py, train_attr.py (nsys sqlite); trace grid tr_grid.sh (capture epochs 60-62).
2026-10-17 21:20 CONTENTION IDENTIFIED = L2 BANDWIDTH (request traffic through the shared L2), DRAM when streams are heavy. Synthetic
co-runners on the other 96 SMs (sched_v60i PUF_INTERFERE, inference on 32 SMs, sync): none 347 us | compute spin 352 | tiny-kernel storm 367 |
training-shaped 96-block storm 360 | DRAM stream 8/24/96 SMs 384/1392/2640 | L2-resident random reads 16/32 MB 719/741 | 256 MB 3898.
NOT SMs, dispatcher, clocks (2730 MHz flat) or L2 capacity (PUF_ACTOR_CACHE_MB null). GPU counters blocked (ERR_NVGPUCTRPERM: host driver
NVreg_RestrictProfilingToAdminUsers) so nsys gpu-metrics/ncu need a host change. Lever = bytes through L2 per sample (fusion).
2026-10-17 22:30 TRAINING IS DRAM-BOUND: training-phase co-runner on the other 32 SMs: none 302 | spin 303 | L2 331 | dram8 379 | dram24 643
ms. Per-kernel sensitivity: nh_relu_bias_bwd most (36 ms/epoch, 1.57x), entity tensors (B x 55 x 64) dominate. Exact probes: duplicating
the relu/bias pass = -4.1% async; NH_POOL_BWD=2 (existing fused pool backward) EXACT, train -3% but SPS flat (rollout ~= training at ~366
ms, co-bound). Best exact stack now = 706K stack + PUF_SCHED_PREFETCH=32 (+ NH_POOL_BWD=2 latent) ~716K. Next big lever = fused entity
training kernel (deterministic, NOT bit-exact -> ask user), and both sides must shrink together.
2026-10-18 00:30 FUSED ENTITY BACKWARD (NH_ENT_BWD_FUSED=1, ocean/nethack/ent_bwd_fused.cuh in the source_cs trainer copy, sched_v66e): one WMMA
pass per entity stream; deterministic (0/150), not bit-exact; matches float64 standalone; sync train 268 -> 232 ms, forward 371 -> 320 us,
async 718.5K -> 759.5K but late-run game-age drift (mean_turn 2360 vs 2506) inflates it -> frozen-policy A/B (PUF_PERF_START_WEIGHTS +
PUF_PERF_FREEZE=1, mature ckpt) queued. Old path's fixed-point bias sums have ~1e-6..1e-5 abs noise (swamps early-training bias grads).
Rollout now CPU-bound: workers 89% stepping, idle 5%, borrowed steps +22-27% cost (~10% of step time). LANDMINES: the trainer saves no
final checkpoint (loop ends an epoch early) -> use checkpoint_interval; grid scripts' run() sets globals S/P/tag -> never name grid vars S or P.
2026-10-18 01:55 MATURE BENCH PROTOCOL (fair, drift-free): score-champion replay corpus /puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
(fixed/s3004 1B, 512 games x 61,440 frames) + sched_v67r PUF_ACTION_REPLAY + PUF_REPLAY_SKIP=20480 + PUF_PERF_START_WEIGHTS/PUF_PERF_FREEZE=1;
grid cr_grid.sh. Results: exact base 548.8K -> fused 576.5K (+5.0%) -> fused + window 200 us 596.7K (+8.7%). Frozen 1.1M mature (183M ckpt):
543.4K -> 577.6K (+6.3%). Mature regime is rollout-bound (env CPU): 1M needs ~1.5x cheaper mature steps; user asked "is there a route to 1M".
2026-10-18 OVERNIGHT LOOP (experiments/nethack-s1-kernel-20261016/overnight: PLAN.md, OV.txt, MORNING.md; log port/LOG.txt): champion-replay mature
bench 2048 x h512 mb4096, final paired: exact base 550.7K | start of night 604.7K | night config 644.4K (+6.6%), then + PUF_SCHED_HOT_CAP=16
(~+1%, final 5b bench pending at writing). All exact (LIVE_PROOF 0/150 over a 150-epoch live run). Kept: 2 slots + lag 2.0; NH_FWD_BRANCH
(encoder branches on 4 side streams, forward -46 us, +2.0%); NH_DEC_BRANCH + NH_PRE_BRANCH + NH_SAMPLER_PAR (-23 us, +1.2%); prefetch 16/25us
(+0.5%); hot cap 16 (borrow 22% -> 10%). Rejected: green learner confinement (only +0.5% after branching, -3.4% young), front-kernel spread
(stage cycles -40% but forward -6 us), zero-copy inputs/actions (PCIe read latency), early action return, windows < 200 us, 3 slots, cap 8/20/24,
adaptive cap (-5%), pweight 1.0. Round-trip price holds at ~5-7% per 100 us -> persistent inference kernel is the next big lever (user's call,
not exact). Binary sched_v78e; patch handoff/sched_overnight_20261018.patch. LANDMINE: ovlib/w64.sh template set PUF_SCHED_HOT_CAP=12
PUF_SCHED_PWEIGHT=1.25 AFTER the per-arm insertion point, so every earlier cap/pweight arm (incl. 10-17 "cap flat") silently ran the defaults
-> always check the generated run_*.sh for duplicate keys (last one wins).

2026-10-18 inventory: fix 1 (skip inv strings) +0.7% exact, below keep rule; prefetch hint pk_invpf exact, box +0.85% but trainer -0.1% → not kept. Latency hiding on inventory is <1%, so array-mirroring the linked lists alone won't pay; only doing less work will.
2026-10-18 engine size: 210K compiled lines / 5,474 funcs; 26% of funcs execute in a 64-game replay (comprehensive corpus, maturity unverified); top 25 funcs = 91% of instructions; monmove.c+mon.c = 63%. Repo ~380K lines incl ~140K unused ports (sys/*, win/X11/Qt/...). Ledger tool: s1-kernel ledger/LEDGER.md + cov.py logic in overnight/MEMMAP.md.
