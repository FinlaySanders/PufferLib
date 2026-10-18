# Overnight NetHack engine loop: morning report (2026-10-17)

FINAL (07:00 UTC). Log: port/LOG.txt. Engine A/B: port/AB_pk_lg_vs_landed.txt. Trainer grid: trainer/V50C6.txt.

## Bottom line
- **Best exact engine: `pk_lg`** = c7 (live-exact stack) + `bl` + `ob` + `lg`. Every kept change passed the CG shadow oracles,
  the 5 quick gates, the 16.7M-decision corpus, the 8- and 128-game hashes, and the **live gate** (3 trainer seeds x 150 epochs,
  per-epoch obs hashes equal to landed). `pk_ob2` and `pk_lg` also replay the new live-policy action corpus to landed's hash (1ba755d9).
- Tonight's gains over c7 (same harness, 18 s box protocol): P-core 49.9K -> 50.9K (+2.1%), E-core 32.9K -> 33.6K (+2.3%),
  box ~945K -> ~960K (+1.5%).
- **pk_lg vs landed (fastnle_ade), measured 06:12-06:26, same obs hashes in every run:** P-core 31,232 -> 50,828 steps/s
  (**+62.7%**, 3 reps), E-core 21,678 -> 33,582 (**+54.9%**, 2 reps), 24-worker box (18 s window) 606K -> 967K env steps/s
  (**+59.4%**, 3 reps).
- **PufferLib 5.0 trainer (pr693 tree), 2048 agents, 2 reps each, final checkpoint hashes identical across engines:**
  | params | bundled engine | landed (fastnle_ade) | pk_lg |
  |---|---:|---:|---:|
  | 5.1M (hidden 512) | 252.6K SPS | 291.5K | 291.1K |
  | 1.1M (hidden 64) | 254.1K SPS | 331.9K | 338.6K |
  Read: the landed engine already gives +15% / +31% over the engine bundled with 5.0; tonight's extra +59% env speed shows up
  as 0% at 5.1M and +2% at 1.1M. In the 5.0 trainer the bottleneck is now the trainer (its env pool / GPU path), not the engine.
  Our own scheduler trainer is GPU-bound at 5.1M x 2048 (landed 420.6K = c7 417.7K).

## Full stack vs original (measured 07:40-08:00, same box, 2048 agents, horizon 128, minibatch 4096, 4 buffers, live training)
SPS = median of the second half of the dashboard SPS readings, the same reading for every run.
| params | original: PufferLib 5.0 trainer + bundled engine | 5.0 trainer + pk_lg | our trainer (sched_v22) + pk_lg | full stack vs original |
|---|---:|---:|---:|---:|
| 5.1M | 252.6K (252.9 / 252.3) | 291.4K | 415.5K (413.3 / 417.7) | **1.64x** |
| 1.1M | 254.1K (254.2 / 253.9) | 339.1K | 494.0K (499.0 / 489.0) | **1.94x** |
At 5.1M our trainer is GPU-bound (landed engine 424.7K, pk_lg 415.5K: the engine no longer moves it). Our trainer seeds envs in
groups of 128 (PUF_BATCH_REPLAY); the copies diverge as soon as the policy samples. The 1.1M runs were launched directly
(the run harness only takes widths 512/1024) and abort at exit writing a state-proof file, after training completed.

## Agent count (our full stack, async on, horizon 128, minibatch 4096, 2 reps each, measured 08:20-08:40)
| params | 2048 agents | 4096 agents | 8192 agents |
|---|---:|---:|---:|
| 5.1M | 415.5K (GPU 99%) | 380.3K (GPU 99-100%) | fails at start: train CUDA graph instantiation assert |
| 1.1M | 494.0K (GPU 51%) | 462.1K (GPU 56-99%) | ~240K (GPU 100%), then the same assert |
More agents does not hide the inference round trip here: the GPU saturates first (rollout inference and training share it).
Bottleneck at 2048 (async off, 1.1M, scheduler stats): forward ~353 us per ~209 rows, round trip ~490 us vs ~310 us of env work
per worker round -> workers idle ~1/3 of the rollout; rollout alone ~550K steps/s vs ~960K env-only.

## Minibatch sweep (our full stack, async on, horizon 128; SPS K; mb 4096 = 2 reps, others 1 rep; measured 08:45-09:40)
| agents / params | mb 4096 | 8192 | 16384 | 32768 | 65536 |
|---|---:|---:|---:|---:|---:|
| 2048 / 5.1M | 415.5 | 424.4 | 405.1 | 407.5 | 417.0 |
| 2048 / 1.1M | **494.0** | 483.1 | 470.0 | 464.9 | 445.7 |
| 4096 / 5.1M | 380.3 | 399.5 | 375.0 | 371.3 | 370.2 |
| 4096 / 1.1M | 462.1 | 473.6 | 453.1 | 452.3 | 418.9 |
| 8192 / 1.1M | fails | - | 402.1 | fails | OOM |
Bigger minibatches do not help (5.1M flat within ~2%, 1.1M falls with minibatch); 8192 agents fails at mb 4096 / 32768 (train CUDA
graph instantiation) and at 65536 (cudaMalloc). Best stays 2048 agents, mb 4096-8192.
Why ~500K and not ~900K at 1.1M: the policy forward costs 1.7-1.8 us per row at hidden 64 vs 2.25 us at hidden 512 (only -19% for
5x fewer parameters): most of the forward is independent of the hidden size (observation encoder). At ~1.7 us/row the GPU caps
inference near ~590K rows/s even without training on it; training shares the same GPU -> ~494K.

## Why small models do not scale (nsys, 1.1M params, async off, 5 s window; scheduler forward graph)
- One forward = 63 kernels / 37 distinct (13 small GEMMs, entity x4, message, inventory x2, blstats, terrain, pointer decoder,
  tokens, 19-head sampling, record scatter, minGRU gates), ~175-180 us of GPU time (avg ~2.8 us per kernel = launch floor),
  ~313 us wall per forward (queueing behind other slots + sync). It barely depends on hidden size or on rows (206 vs 512).
- One training epoch = ~116.5K kernels, ~78% of them Muon Newton-Schulz small GEMMs (36 matrices x 15 GEMMs x updates).
- PUF_MUON_FUSED_SMALL=64 (21 matrices fused): 493.4K vs 494.0K -> training is hidden by async; the rollout forward round trip is
  the critical path. Lever: fewer kernels per forward (fused/mega-kernel forward for small hidden sizes) -- trainer/model work.

## Contiguous observation staging (PUF_SCHED_ZERO_COPY=3), 10:20-11:00
Diagnosis (nsys, 1.1M async): each forward's batched observation copy (~2 MB as ~370 scattered row segments) cost ~5.1 us of
slot-thread CPU time per row inside cudaMemcpyBatchAsync (median 828 us per call) and ~3.4 us of DMA per row; with 4 slot threads
that alone reproduces ~490K steps/s. Fix: the inference ring doubles as a pinned staging buffer -- a worker copies the observation
it just produced into its ring position, each forward is one contiguous copy. Patch: handoff/sched_contiguous_staging.patch
(trainer copy source_cs, binary sched_v23cs). Every run below: 150/150 per-epoch observation hashes identical to baseline.
| params | baseline (mode 2, best window) | contiguous staging (best window) | gain |
|---|---:|---:|---:|
| 1.1M | 494.0K (default) / 528.0K (300 us) | **599.4K / 597.9K (300 us)** | +21% vs 494K |
| 5.1M | 415.5K (default) | 428.6K (default) | +3.2% (GPU-bound) |
vs the original (PufferLib 5.0 trainer + bundled engine): 1.1M 254.1K -> 599K = 2.36x; 5.1M 252.6K -> 428.6K = 1.70x.

## Delta observation transfer (PUF_SCHED_ZERO_COPY=4), 11:05-12:00
Host keeps a shadow of what the GPU holds per game (obs | mask, 32-byte blocks); after each step the worker sends only changed
blocks as a record in a pinned byte arena reserved alongside the inference ring (one contiguous range per forward); the GPU keeps
every game's row and a kernel applies the records and writes the rows the forward reads. Exact: 150/150 per-epoch hashes in every
run, PUF_SCHED_DELTA_VERIFY=1 compared every row with a full copy: 0 bad rows in 118 epochs. Patch: handoff/sched_staging_and_delta.patch.
Data: ~344 bytes per row vs 5,568 full (16x less); forward round trip ~390 us vs ~600 us (staging).
| 1.1M, delta | window 200 | 300 | 400 | 600 | 800 | 600 + cap 24 | 600 + cap 32 | 600 + adaptive cap |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| SPS | 552.2K | 536.1K | 571.4K | **603.0K** | 420.3K | 582.8K | 581.0K | 519.1K |
Ties contiguous staging (599K): the copy is solved, but the GPU is now ~100% busy (dashboard), ~0.43 s epochs of which training
alone is ~0.36 s under contention: next levers are GPU work (training cost / replay ratio, forward kernel count) or a second GPU.

## Rollout vs training, careful profile + staging race fix (12:00-14:10)
- async epoch = max(rollout, training): with the rollout alone (async off) ~0.43 s and training alone ~0.31 s per 262K steps
  at 1.1M, training is fully hidden; the ROLLOUT is the critical path.
- The rollout is CPU-bound (exact per-worker accounting, sched_v25wk/v26, PUF_SCHED_TRACE=1): per ~0.44 s rollout each worker
  spends ~72-80% stepping, 6-15% in the staging hook, ~10% idle, ~2% scheduler overhead; GPU idle ~70% of the rollout.
  Steps cost ~29.6 us in the trainer (P 24.3 / E 33.8) vs 23.8 us in the box harness (same engine), and harness workers are
  97% utilized: those two gaps are the distance between ~600K and ~970K. NOTE: busy_mean in SCHED_STATS is seconds per
  epoch, not a fraction (misread for most of the night).
- Hot caps 24/48/96, least-progress-first selection (PUF_SCHED_LPF): no gain. Run-to-run noise on this box is up to +-10%;
  compare with interleaved repeats.
- BUG FOUND AND FIXED: contiguous staging reused a popped ring row before that forward's async copy had read it (most likely
  right after the segment-start burst fills the ring) -> nondeterministic divergence (seen once a faster pop widened the window).
  sched_v27: popped rows/records stay reserved until the forward completes (es_infer_release), ring 2A+1. 5/5 interleaved runs
  exact; mode 3 (300 us) 596.9/590.6/592.7K, mode 4 (600 us) 560.8/620.2K. Patch: handoff/sched_staging_and_delta_v27.patch
  (the earlier staging patches are marked SUPERSEDED_racy_*).

## What was tried (exact unless stated; P / E = single core, box = 24 workers, 18 s, >= 3 reps)
| item | what | result | kept |
|---|---|---|---|
| c7 | live-exact stack: c6 (no fo, no fe) + fo2 (find_offensive cheap exits on the current form) | live-exact 3/3; P +0.26% vs c6 | base |
| k1-k5 | monster-turn micro edits: set_apparxy stores, species bits + object prefilter, out-of-line slow paths, LCP (imm16) stalls | all within noise (k2 -1.0%) | no |
| bt | k4 track draws without branches (ordered hit pairs, conditional ISAAC64 index steps, exact divisibility test) | exact (BT_ORACLE 0); P -1.59%, E +0.60%, box -0.73% | no |
| PB | phase batching in the harness: step 16 games, then pack the 16 | +0.74% single core, but needs 16-game cohorts: box -16.8% | no |
| clang | clang-18 IR PGO + ThinLTO, same source | P +0.23%, E -1.8%; diverges on the Sept score corpus | no |
| **bl** | money_cnt(invent) from the cached inventory walk (~15 full walks per step in update_blstats / botl) | **P +1.19%, E +0.94%, early +2.14%, box +0.40%** | **yes** |
| m1 | isok / on_level without short-circuit branches, timeout pre-scan in 4 OR chains | P -0.40%, E +0.62%, box +0.09% | no |
| **ob** | hot lazy per-env tables (objects, obj_descr, muse, gbuf, artilist) allocated at context creation; accessors are plain loads | **P +0.38%, E +1.61%, box +0.91% (962K)** | **yes** |
| **lg** | leprechaun findgold(invent) (full hero-inventory walk) from bl's cache | **P +0.44%, E +0.31%, box -0.20% (noise)** | **yes** |
| nw | nle_weight per-item body as selects | P -1.54%, E -0.94%, box -0.46% | no |
| fs | flush_screen walks per-row changed bitmasks (kept by show_glyph / newsym_force / clear) | exact; P -0.75%, E -0.60%, box -0.87% | no |

Lesson of the night: rewriting branches as straight-line code (bt, m1, nw) costs P-cores more than the mispredicts it removes
(it sometimes helps E-cores); removing repeated pure work (list walks and first-use tests: bl, ob, lg) wins on every core.

## Where the step goes now (gold profile of pk_ob2: -g PGO twin, P-core perf + callgrind)
- Monster subsystem 56.4% of step cycles (window+selection 8.9, upkeep 7.0, search 6.6, entry 5.8, post-move 5.7, slow path 5.4,
  RNG refill 4.9, movemon 4.5, dispatch 4.5, elig 2.4, execution 0.8); 532 of 1,136 mispredicts per step.
- Outside it: ISAAC64 refill/draws ~6%, vision ~6%, display ~5%, the (old) A/B-harness packer 12%, fill_obs 3%,
  update_blstats 0.6% (was 1.8% before bl).
- The profile is flat: no single source line costs more than ~1% of step cycles.

## Monster kernel: where the floor is
- The fast turn is ~1,770 instructions per fast move including per-monster upkeep, IPC ~3.4, ~4.5 mispredicts per move.
- Tonight's monster-turn edits (k1-k5, bt) all landed in noise or lost: the remaining turn cost is spread across ~10 phases at
  4-9% each, and its mispredicts are mostly RNG-outcome entropy, which moves rather than disappears when a branch is rewritten.
- A further large step needs the whole-turn kernel of KERNEL_V2.md built offline first: trace corpus of in-shape turns ->
  standalone kernel bit-exact on the trace -> port. Prize if S1 shrank by a third: ~15-20% of step time. It is a multi-day
  build with high exactness risk, not something the incremental loop can reach.

## Training context
- Our scheduler trainer (sched_v22) at 5.1M params x 2048 agents is GPU-bound: landed 420.6K vs c7 417.7K SPS.
- PufferLib 5.0 trainer x 2048 agents (best5 engine, last night): 252K -> 290K SPS at 5.1M, 253K -> 340K at 1.1M. There the 5.0
  env pool sets the ceiling, not the engine (the box harness reaches ~960K env steps/s).

## New tools
- Live-policy action corpus: `livecorpus/actions` (4 buffers x 128 games x 19,200 steps), recorded with PUF_ACTION_RECORD on the
  per-buffer collector (the recorder is not wired into PUF_SCHED). Landed, c7 and pk_ob2 replay it to the same hash
  (1ba755d9d04abd63): a cheap offline check with real training actions.
- port/morning_chain.sh, gold/prof_best.sh, livecorpus/record2.sh / replay_best.sh, patches patch_{bl,ob,lg}.py.

## Next steps
0. For training throughput the next lever is trainer-side (5.0 env pool / GPU path), not the engine: at 2048 agents the
   engine now outruns both trainers.
1. Land bl + ob + lg on fast-nle (patch + one live 1B seed under gdb, per the landing rule); ob edits generated files
   (nh_ctx_gen.c): fold it into tools/gen_ctx.py.
2. More of the paying pattern: remaining repeated pure work in the status / obs path (ACURR x 7 + weight_cap per bot() call,
   nle_weight as a cache, findgold(minvent) on leprechaun turns).
3. Add the live corpus replay to the round gates (catches live divergences before the 5-minute live gate).
4. Whole-turn kernel (KERNEL_V2.md) only as a dedicated offline project.

## Why the rollout costs what it does, and fixes (2026-10-17 afternoon, 1.1M, async, mode 3, all exact 150/150)
- STEP COST = INFERENCE ROUND TRIP. Box harness, same engine/games/workers, only a mock forward latency (timestamp, no thread):
  0 us 944/954K SPS, 300 us 751/749K, 600 us 605/588K, 1000 us 469/462K; workers >= 93% busy throughout. To hide a round
  trip a core rotates rt/step games (~20-30); their state no longer fits L2/L3, so the same instructions wait on DRAM (host
  counters earlier: cycles/kinstr 350 -> 434 from rotation 1 to 16). Memory pressure is visible: a 1 MB H2D probe runs at
  23.0 GB/s beside the warm harness, 14.0 GB/s beside the 600 us harness (fewer steps, 40% less DMA bandwidth).
  Scheduler order shows the same: least-progress-first picks the stalest games and makes borrowed steps +50% dearer.
- Staging hook: global ring spinlock + 4 polling slot threads. Lock-free reservation (PUF_SCHED_LF=1): +1.3%.
- Tail idle: LIFO borrowing (warmest) starves a few games, which then finish one round trip per step. Deadline guard
  (PUF_SCHED_LAG_K=1.5): pull a parked game only once its remaining steps no longer fit the expected segment: +1.4%.
- Streaming-store staging (PUF_SCHED_STAGE_NT=1): staged rows bypass the cache, steps 6-9% cheaper: +4.1%.
- Event polling for the forward (PUF_SCHED_FWD_POLL=1) + tpause slot wait: +0.3% (round trip -31 us).
- Mode 5 (lock-free delta records in mapped pinned slots, GPU reads them over PCIe): exact (verify 0 bad rows) and the
  rollout itself is faster (steps -6%, forward 79 -> 70 ms/game) but the apply kernel's PCIe reads cost GPU time:
  epoch 463 ms vs 413, 563K vs 625K. Not kept.
- Stack: 590.8K (v27) -> 625.2K (LF + NT + LAG + POLL + tpause), every run exact.
- REGIME CHANGE: at the best stack the rollout finishes at ~390 ms but the epoch is 413 ms: training under contention is now
  the critical path (training alone ~310 ms; inference forwards on the same GPU slow it ~100 ms). Next levers are GPU-side.
- nsys async forward anatomy (median): H2D 210 us for ~1 MB (5 GB/s, DRAM contention), gap 55, 63 kernels 318 us
  (181 in sync), D2H 12, blocking-sync wake 46.

## Grouped Muon (2026-10-17 evening; user: keep Muon, try fewer launches)
- 36 matrices through Muon (29 in the encoder, 9 of them lookup tables), ~45 kernels each per optimizer step, 113 steps/epoch
  (replay_ratio 1.78). PUF_MUON_GROUPED=1: all matrices per Newton-Schulz stage in one launch (gram split into 256-row chunks +
  fixed-order reduce, poly, update; ~22 launches/step vs ~1600), deterministic, numerics within bf16 (vs float64 NS: median
  1.01% / max 4.54%, identical to the per-matrix path; 20/36 matrices bit-identical). Needs PUF_MUON_LANES=1: empty lane
  fork/join otherwise falsely serialises inference behind the training graph (forward launches waited up to 175 ms).
- 706.0K vs 673.2K (+4.9%, 3 interleaved pairs); Muon per step 605 -> 242 us; training alone 311 -> 278 ms. Now rollout-bound.
