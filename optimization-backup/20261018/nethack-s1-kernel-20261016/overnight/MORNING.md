# Overnight optimisation report (2026-10-17 23:45 -> 2026-10-18 ~08:40 UTC)

## Headline
Mature-regime SPS on the score-champion replay bench (identical mature games in every arm, frozen 1.1M weights, 2048 agents x
horizon 512, minibatch 4096), final interleaved paired bench on one binary (sched_v78e):

| config | SPS | forward (us) |
|---|---|---|
| exact base (no tuning flags) | 550.7K | 394 |
| start of night (prefetch + fused pooling + fused entity backward + 200 us window) | 604.8K | ~300 |
| night config without the hot cap | 644.1K | ~215 |
| **final config** | **649.9K** | ~215 |

**+7.5% over the start of the night, +18.0% over the exact base.** Every change kept tonight is bit-exact: per-epoch observation
hashes of live from-scratch training are identical to the reference (0 of 150 epochs differ over a 157M-step run; the complete final config also 0 of 37 against the reference). Early training is
not slower (~700-710K); in a 150-epoch live run the gain grows from +0.5% (young games) to +2.3% (epochs 100-148, mean turn 8.9K).

Final config (env on top of the existing stack):
`PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 NH_FWD_BRANCH=1 NH_DEC_BRANCH=1 NH_PRE_BRANCH=1 NH_SAMPLER_PAR=1 PUF_SCHED_PREFETCH=16 PUF_SCHED_PREFETCH_US=25 PUF_SCHED_HOT_CAP=16`
Binary: trainer/binaries/sched_v78e. Code: handoff/sched_overnight_20261018.patch (full trainer-copy diff vs the base source, matches
the binary, applies cleanly). Bench scripts: overnight/ovlib.sh + p5b.sh. Full log: port/LOG.txt; raw results: overnight/OV.txt.

## What binds, in plain words
- Mature rollouts are CPU-bound: the 24 env workers spend ~91% of each epoch stepping games; training alone needs ~1.2 s of
  the ~1.63 s epoch, so the GPU learner still has ~25% headroom.
- A game sends its observation to the GPU and waits for its action (the "round trip": ~110 us queued for a batch + ~215 us
  forward). I priced this directly by holding actions back on purpose: +50/100/200/300 us costs 3.5/6.3/10.4/15.0% SPS. The
  cost comes mostly from scheduling: each worker keeps a hot set of 12 games; when the round trip is longer than 12 steps,
  workers run out of their own ready games and step other workers' games instead, which are colder in the cache (+20-35% per
  step). So **every 100 us cut from the forward is worth ~6-7%**, and that is where tonight's gains came from.
- Hardware counters (start of night): while a game waits its state leaves the core's caches (L2 misses x26, DRAM x20 vs a
  zero-latency harness). TLB misses are minor (~3% of cycles), so huge pages are not a lever.

## Wins tonight (all exact)
1. **2 inference slot threads instead of 4 + deadline guard 2.0**: +2.6%. Fewer polling threads sharing P-cores with workers.
2. **Parallel encoder branches (NH_FWD_BRANCH)**: the encoder's independent parts (map, terrain, inventory, monsters, items,
   spells) used to run one kernel after another; they now run side by side on 4 extra GPU streams inside the same CUDA graph.
   Same kernels, same results. Forward -46 us, **+2.0%**.
3. **Decoder branches + scheduler gather overlap + faster sampler (NH_DEC_BRANCH, NH_PRE_BRANCH, NH_SAMPLER_PAR)**: the
   decoder's three matrix products run side by side; the scheduler's state gather overlaps the encoder; the action sampler
   stages each row in shared memory and computes its exponentials in parallel, keeping every sum in its original order.
   Forward -23 us, **+1.2%**.
4. **Earlier input streaming (prefetch 16 rows / 25 us)**: 94% of observation rows reach the GPU before their batch closes
   (was 89%). Forward -8 us, **+0.5%**.
5. **Hot set of 16 games per worker (was 12)**: workers run out of their own ready games less often, so they step other workers'
   (colder) games on 10% of steps instead of 22%. **+0.9%**. 8 games is too few (-1.3%), 20+ too many (games go cold, -1.6/-5.9%).

## Tried and rejected (measured, exact unless noted)
- Learner confined to part of the GPU (green context): +1.7% before the forward got faster, only +0-0.5% after, and -3.4% on
  young training-heavy runs -> not in the default. (A mature-only option: learner on 112 SMs, +0.5%.)
- Batching window 50-150 us and 3 slots: more, smaller forwards cost more than the waiting they save (-1 to -11%).
- Agents 1024-1536, borrow delay, slot/main-thread placement, more workers on hyperthreads, quiet slot waits: flat or worse.
- P-core ownership weight 1.0 (-1.4%) / 1.5 (noise); adaptive hot cap (-5%); same-L2-cluster borrowing (+0.8% alone, adds
  nothing on top of the hot cap 16); early action return (-0.2%).
- Harness bug found and fixed: the run template set the hot cap and P-core weight AFTER the per-arm overrides, so every hot-cap
  and weight test before ~07:20 (and the 10-17 "hot cap is flat" result) silently ran the defaults. Re-tested properly -> win 5.
- Front-kernel rebalancing (1024 threads, staggered stages, batched message gathers): exact, stage cycles -40%, but the forward
  only moved 6 us -> within noise.
- Zero-copy inputs/actions (GPU kernels reading/writing pinned host memory instead of copies): slower forward (PCIe read
  latency) -> -0.2%.
- Next-game software prefetch in the engine: -2% (the burst competes with the current step).
- glibc huge pages: flat.

## What to do next
0. **Keeping cuBLAS (your point)**: rather than a hand-written persistent kernel, move only the scheduling onto the GPU: a
   per-slot CUDA graph with a conditional while-node (CUDA 12.4+) that waits on a pinned flag, runs the existing captured forward
   (same cuBLAS kernels -> bit-exact) and writes actions back, so the host never launches. Targets the ~60 us before the first kernel
   plus host polling; guess -30..-50 us (~+2-3%). Our own kernels in the ~150 us span (front 30 us, sampler, post, cosine) can keep
   being trimmed exactly. Proposed first test: wrap today's forward in a while-loop graph and time flag -> actions with training on.
1. **Forward latency is still the measured lever** (~5-7% per 100 us of round trip, re-measured after tonight's changes), but there is no
   cheap way left to pull it: tonight's exact graph-level overlaps took the forward from ~300 to ~215 us, and the remaining ideas tried
   (zero-copy inputs, early action return, front-kernel rebalancing) were flat or negative. The persistent inference kernel is NOT a ready
   answer: the 10-17 prototype reached only 506K vs a 706K baseline (too slow per micro-batch, ~520 us per 30 rows, and its register use
   stopped training from sharing the GPU). It did confirm the mechanism (worker steps 29.5 -> 23.6 us with fast returns). Making it pay would
   need a much faster kernel that leaves room for training; a large, uncertain project, and not bit-exact. The pricing curve was measured by
   adding delay; gains from removing delay below today's ~215 us forward are an extrapolation.
2. **Engine cost per mature step** (monster movement ~25% of the cold-step penalty, observation pipeline ~15%): slower work, needs the
   live gates, but it is the other lever and it does not depend on the GPU.
3. **Training has ~25% headroom** at this config; once rollouts get ~20% faster the learner becomes the wall again (fused backward kernels
   are the known DRAM lever there).
4. No learning curves were run (as asked); all kept changes are exact, so none are needed for them.
