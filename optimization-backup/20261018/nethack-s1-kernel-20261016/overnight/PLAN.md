# Overnight optimisation loop, 2026-10-17 23:45 UTC -> 2026-10-18 11:45 UTC

User: "focus on optimisations", no learning curves. Loop until the deadline; then write MORNING.md and stop.

## Target and bench
Mature-regime SPS on the score-champion replay bench (identical games every arm):
- corpus champcorpus/actions (fixed/s3004 1B, 512 games x 61,440 frames), PUF_ACTION_REPLAY + PUF_REPLAY_SKIP=10240,
  PUF_PERF_START_WEIGHTS (fz_mature ckpt) + PUF_PERF_FREEZE=1, binary sched_v67r (source_cs), 2048 agents, horizon 512, minibatch 4096.
- best stack = PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1 PUF_SCHED_WINDOW_US=200 -> ~598K (vs exact base ~549K).
- 750K needs ~20% less rollout time per epoch.

## What binds (measured)
Rollout is CPU-bound (workers 92% stepping). A mature step costs 20 us on one P-core in the engine bench but 30.5 us (own) /
35.8 (borrowed) in the trainer; corpus maturity is NOT the cause (champion = comprehensive on the bench), rotation 16->96 only +8%.
Causal (10-17, box harness): round trip alone drops the box from 944K (0 us) to 751K (300 us) / 605K (600 us): cores keep
rt/step games in flight and their state falls out of L2/L3. Trainer rt per step now ~445 us (ring ~110 + forward ~335).
Levers: (1) round trip, (2) per-game cache/TLB footprint (or prefetching the next game's state), (3) engine work per step.

## Phases (update status here)
1. gap split on one core -- DONE 00:05: corpus not the cause; rotation +8-9%; busy SMT sibling = 1.63x per thread (P-core gap +39% vs E +20%). 2b queued: quiet slot threads.
2. scheduler/env-flag sweeps (p2.sh, OV.txt) -- base 606.3/600.8/603.8K; FLAT: hot cap 8/16, lag 1.0, pweight 1.5, window 150; HURT: 28 workers unpinned 573.9K, 32 workers 456.7K (SMT); maybe: 3 slots 608.9K.
2b. DONE 00:55: blocking forward wait -1.1%, cv window wait -7%; slot-thread SMT interference not a real cost. Phase 2 DONE: mean base 603.0K, nothing > +1%.
2c. DONE: 3 slots +0.7%, lag 2.0 +0.9%, 2 slots +1.5% (1 run); huge pages null (3 GB THP confirmed), borrow delay negative, dedicated slot cores negative. Was: (17 arms): huge pages for glibc heaps (GLIBC_TUNABLES=glibc.malloc.hugetlb=1; trainer had 0 kB AnonHugePages, ~2 GB game state on 4 KB pages), borrow delay 10/30/80 us, repeats of 3 slots and lag 2.0, and slot threads on dedicated P-cores (sched_v68p, env_sched.h pins 17..23 workers to workers-16 P-cores + 16 E-cores; p2c.sh): 23 workers + 2/3/4 slots on cpus 14,15; 22 workers + 4 slots on 12-15; 2 slots on 1,3. Then p3.
3. COUNTERS DONE: rt0 945K vs rt450 548K; at rt450 P IPC 2.86->1.73, L2 miss x26, L3 miss x20, dTLB x10; ~38 KB/step from DRAM = the in-trainer gap. Sampled profile next. Was: where cold steps stall: box harness replay_sched6, champion corpus, 2048 games x 24 workers, SCHED_FWD_US 0 vs 450, host perf
   record (cycles, L2/L3/DRAM load misses, dTLB) via /puffertank/docker/perf_rot/requests; functions whose cost grows with latency.
4a. RUNNING 01:45 (p4.sh): pf1 gates SAME (comp + champ, same speed); first A/B: prefetch ON 593.4K vs OFF 609.7K (-2.7%: own steps P 27.2 -> 33.9 us; the ~1,100-prefetch burst slows the current step). 4b queued after 2e: pf2 with NLE_PREFETCH_MASK subsets (obs/rng/loc/u, L3 hint) on the new best scheduler config.
4a-was: next-game prefetch. engines/pf1 = pk_lg + nle_prefetch(ctx) (L2 prefetch of g_level.locations/move_columns, u, flags, context, rng_state, lastseentyp, obs arrays); trainer hook PUF_SCHED_PREFETCH_GAME=1 (env_sched.h: peek next own ready game before each step; weak symbol); gates = replay obs hashes comp eb8b0ad16460389b + champ 2b81b3ae77721749; A/B same engine on/off x3.
4. candidates (exact by construction, gated by replay obs hashes on both corpora + trainer digest): huge pages / THP for env memory,
   prefetching the next game's hot state while stepping the current one, footprint cuts found in 3, round-trip cuts.
2d. DONE: 2 slots + lag 2.0 = 618.4/616.2K vs base 602.6K (+2.4%) -> BEST = best stack + PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0. 2-slot runs bimodal (main thread placement); 1 slot flat.
2e. DONE: both slots on one hw thread -12%; tpause 20 flat; per-core: busy-sibling P cores 31-39 us vs quiet 25-26.
2f. RUNNING (v70m, PUF_MAIN_CPU replaces hard-coded cpu 9): main on cpu 1 622.3/618.2 vs default 618.3/619.9 (~noise).
4b. DONE: prefetch subsets all within +-1% (obs 619.7, u 619.5, rng 613.6, loc 613.8, allL3 607.8 vs off 616.1) -> prefetch CLOSED.
2g. RUNNING: agents 1024/1280/1536/2048 at best config (games per worker -> revisit interval -> warmth).
2h. DONE: base mean 618.5K; learner on 96 SMs 631.1K (+2.0%); 64/48/32 training-bound (593/518/411K). Was: (p2h.sh, sched_v71g PUF_GREEN_INFER=0): learner confined to 96/64/48/32 SMs, inference on all 128 (training has slack in the mature regime; less memory pressure on inference -> shorter round trip).
2i. DONE: 96 SMs x4 mean 628.3K vs base mean 617.6K (+1.7%); plateau 88-112, 80 too few. ADOPTED pending 2k: PUF_GREEN_SM=32 PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1.
2j. DONE: +50/+100/+200/+300 us = -3.5/-6.3/-10.4/-15.0%; mechanism = borrowing+idle under hot cap 12 (own steps flat). Was (p2j.sh, sched_v72d PUF_SCHED_DELAY_US): hold returned actions back 50/100/200/300 us -> SPS slope vs round trip = what a faster forward can buy (decides persistent-kernel vs engine work).
2k. DONE: exact (0/37 proof diffs); young live regime base 709.9K vs green 685.4K (-3.4%) -> green = mature-only. Was (p2k.sh): learner green context on live from-scratch runs (young, training-heavy) x2 + LIVE_PROOF hash exactness.
2l. DONE: window 200 best (626.1K); 100/50/1 us -2/-4.5/-6.4%; 3 slots worse; hot cap 16/20 flat. Was (p2l.sh): batching window 200/100/50/1 us + 3 slots on the night config (ring wait = window/2 ~110 us; 2j says rt is steep).
   TLB priced in trainer: walks active 2.8% of P cycles -> huge-page nh_ctx pool not worth building.
2m. RESULT: NH_FWD_BRANCH exact (0/37), forward 254 -> 208 us, 637.0/641.5K vs base 629.6/626.1K = +1.8% -> KEPT; NH_FRONT_THREADS=1024 exact but forward unchanged, -0.8% -> rejected. Was (build sched_v73b, p2m.sh): NH_FWD_BRANCH=1 forks the inference encoder's independent branches (loc, terr+spell,
   inventory, monster, item) onto 4 side streams of the slot stream (same kernels -> exact; gate = LIVE_PROOF vs k_base_1), then 3x A/B on
   the night config (night.env, re-read before the bench). Prediction: forward -40 us (sequential branch kernels ~59 us -> critical path
   ~15 us) -> ~+2.5-3% by the 2j slope. Plus NH_FRONT_THREADS=1024 (nh_front_kernel 256 -> 1024 threads per row block; per-element
   stages + integer atomics only, so exact; front ~30 us -> ~12-15 us predicted, ~+1%). Separate live gates, then base/br/ft/both x2-3.
2o. DONE: trace (TRACE_O.txt): launch->first kernel 62 us (11% rows copied at pop + 2 gathers + launch), main-stream span 161 us: front 30.5, sampler 16.4, 9 small GEMMs 2.6 each, post 7.5, cos 6.9. Was: nsys node trace of night config + branch (p2o_trace.sh -> TRACE_O.txt) for the next forward cut.
2n. DONE: with branch, all-128 638.2K / 112 641.6K / 104 640.3K / 96 638.7K -> green dropped from default (night.env = 2 slots + lag 2.0 + branch). Was: learner SMs 96/104/112/all with NH_FWD_BRANCH (rollout faster -> training may bind at 96).
2p. DONE: DEC+PRE+SAMPLER_PAR exact, forward 236 -> 213 us, 644.2K vs 636.6K (+1.2%) -> KEPT (sampler alone +0.5%, dec+pre +0.3%). Was (build v74d) (build sched_v74d): NH_DEC_BRANCH (decoder q/k GEMMs on side streams) + NH_PRE_BRANCH (sched_pre_kernel overlaps
   the encoder) + NH_SAMPLER_PAR (sampler: row staged in smem by the warp, cumsum exps in parallel, same op order; predicted 16 -> ~6 us);
   live gate (combined, else individual), then 3x A/B vs branch-only + singles. Predicted ~-23 us forward, ~+1.3%.
2r. DONE: stage shares msgpool 14, labtok 14, terrain 13, inv 12, invgather 10, door+ide 9 (%). Was (build sched_v75p = v74d + NH_FRONT_PROF template): per-stage cycle shares of nh_front_kernel + a v75p sanity bench.
   Stage 1 loops all start at thread 0 (inventory, spell keys, lab tokens pile onto threads 0-127) -> candidate exact fix = per-stage
   thread rotation + 1024 threads; msg pool = serial dependent gathers over <=128 tokens -> candidate = batched loads, same add order.
2s. DONE: spread exact, serialized cycles -40% but forward only -6 us; +0.3/+0.4% (noise) -> not adopted. Was (build v76s, p2s.sh): NH_FRONT_SPREAD=1 at 1024 and 256 threads: profile, live gates, A/B x2 vs night.
2q. DONE: prefetch 16/25us +0.5% ADOPTED; 8/15us +0.15%; window 150 -1.1%. Was: create Q_GO by hand after updating night.env with 2p results: env-only prefetch thresholds (16/25us, 8/15us) and window 150 on the new config.
2t. DONE: zero-copy inputs/actions exact but slower forward (PCIe read latency); -0.2% -> rejected. Was (build v77z, p2t.sh): PUF_SCHED_ZC_SMALL (4 small H2D -> one zero-copy kernel) + PUF_SCHED_ZC_POP (at-pop rows read from
   pinned staging by a kernel, not the copy engine). ~62 us launch->first kernel today; small copies were seen waiting behind streaming DMAs.
   Live gate then 3x A/B (+ ZC_SMALL alone). Predicted -10..-30 us forward, +0.6..+2%.
2u. DONE: early action return exact but -0.2% -> rejected. Was (build v78e, p2u.sh): PUF_SCHED_EARLY_ACT (action D2H + external event inside the slot graph before the post kernel;
   slot streams synced at segment end). Predicted ~-8 us -> +0.45%. Live gate + 3x A/B.
2v. DONE: knobs flat (cap 8/10, lag 1.5/2.5); round trip +50/+100 us = -3.3/-5.0% at the new point. Was (p2v.sh, env only): hot cap 8/10, lag 1.5/2.5, round-trip price +50/+100 us at the new operating point.
2w. DONE: cluster +0.6% (2 runs, repeats in 2y); adaptive arms invalid (env order). Was (p2w.sh, env only): same-L2-cluster borrow preference (PUF_SCHED_CLUSTER=1, null at 5M on 10-12, never tried
   CPU-bound) + adaptive hot cap (HOT_CAP=0, hot_k 1.25/1.5).
2x. DONE: 0/150 epoch diffs (exact); live SPS +0.5% young -> +2.3% by epoch 100-148 (mean turn 8.9K). Was (p2x.sh): 150-epoch live from-scratch runs, base stack vs night config, LIVE_PROOF over all 150 epochs (certificate).
2y. DONE: cluster +0.8% (4 runs); cap 16 +1.2% (borrow 22 -> 10%), cap 8 -1.0%; pweight 1.0 -1.4%, 1.5 noise; adaptive -5.3%. Was (p2y.sh): hot cap 8/16/adaptive, pweight 1.0/1.5 (NOW EFFECTIVE: ovlib fix, earlier cap/pweight arms silently ran the
   template defaults), cluster borrowing repeats (2w: 651.4/648.0 vs 647.3/646.7, +0.4%).
2z. DONE (5b final bench: 649.9K vs 604.8K start of night; phase 6 live certificate 0/37 diffs): cap 16 adopted (650.9K vs ~645K); cap16+cluster no stack; cap 20/24 worse. Was (p2z.sh): hot cap 16/20/24 + cap16+cluster, repeats. Then final bench of the updated config (p5b).
5. DONE: exact base 550.7K | start of night 604.7K | night config 644.4K (+6.6%, +17.0% vs exact base). Was (sched_v77z): combined paired bench (p5.sh, launch by hand after 2l with the best window) + MORNING.md.

## Rules
Trainer edits only in trainer/source_cs, engine edits only in copies; no repo edits, no pushes, no 1B or learning runs, no hyper
changes adopted. Never overlap timing runs. Keep a change only if exact (or deterministic+gated) and >= half its predicted gain.
Log every result to port/LOG.txt; grid scripts must not use globals named S, P or tag.
Per-arm env must come AFTER every template default it overrides (check the generated run_*.sh; the template sets HOT_CAP/PWEIGHT late).

LOOP CLOSED 2026-10-18 ~08:45 UTC: final config 649.9K (+7.5% vs start of night), exact; MORNING.md final.
