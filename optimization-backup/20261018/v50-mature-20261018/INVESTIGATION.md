# Speed investigation: PufferLib 5.0 vs our stack (2026-10-18)

All runs on the 14900K + RTX 4090 box, one timing job at a time. Mature regime = score-champion replay (identical games in every arm,
verified by per-epoch mean game turn), fast-forwarded 10,240 frames. SPS = agents x horizon / mean epoch wall time over the second half.

## Questions
1. Labels: is every arm what it claims (cuBLAS workspace fix present/absent, which engine loads, same games)?
2. cuBLAS workspace fix (PR 693): +56% young (PR report) vs +3% mature here at the 15M shipped config. Why? Is 171.9K ~ 178K a coincidence?
3. At 15M our trainer (107.8K) is slower than 5.0 + fix + our engine (171.9K). Which of our training-side changes causes it?
4. Do the 1.1M results (4.5-4.7x vs 5.0) survive the same checks?
5. Which conclusions generalise across regime (young/mature), model (1.1M/15M) and agents (512/2048)?

## Evidence (filled in as measured)
### E1. 15M shipped config (config/nethack.ini: 512 agents x h512, mb 4096, replay_ratio 1.78 -> 113 updates/epoch in both trainers),
mature replay, champion 15M weights (champ10f_s3004, 15,552,136 params) loaded in both trainers
| arm | runs (K SPS) | mean |
|---|---|---|
| 5.0 as released (6ffa5b10), bundled engine e7f6568 | 109.8 / 109.9 | 109.9K |
| 5.0 + cuBLAS workspace fix (PR 693 tree 3719caaa), bundled engine | 113.3 / 113.8 | 113.6K |
| 5.0 + fix + our engine (pk_lg via LD_LIBRARY_PATH) | 171.9 | 171.9K |
| our full stack (sched_v79s, final config) | 107.7 / 107.8 | 107.8K |
Init weights instead of champion weights (5.0 as released): 110.6 / 110.8K -> weights do not change speed under action replay.
Our run's training-only final epoch: 2.10 s (> 5.0+fix+pk's whole 1.52 s epoch).

### E2. Labels (Q1)
- 'as released' copy = 5.0 @ 6ffa5b10: 0 references to the workspace fix (cublas_init_stream) in src; 'fix' copy = PR 693 tree @ 3719caaa: 9 references.
- Both binaries locate libnethack via RUNPATH (LD_LIBRARY_PATH overrides it). Without override the 'fix' copy loads its own vendor/fast-nle
  (e7f6568) build (LD_DEBUG 'calling init' confirmed); the pk_lg override check is re-run (first grep caught only search-path lines).
- Same games in every mature arm: per-epoch mean game turn identical (e.g. 18962.69 / 18809.55 / 18845.43 at 512 agents).
- 5.0 trains from init weights even with --base.load_model_path (it only loads for eval); a PUF_PERF_START_WEIGHTS hook was added to the
  5.0 copies so the 15M arms start from the champion weights ('PERF_START_WEIGHTS loaded' in every log).

### E3. cuBLAS workspace fix is regime-dependent (Q2)
5.0, 15M shipped config, live from scratch (young, seed 73, 5M steps) vs mature replay:
| arm | young | mature |
|---|---|---|
| as released | 112.6K | 109.9K |
| + fix | 173.1K (+54%; PR report: 114 -> 178K) | 113.6K (+3%) |
| + fix + our engine | 173.5K | 171.9K |
Reading: with the fix, 5.0 at this config is capped by the GPU at ~173K. Young games are cheap enough to reach the cap with either engine
(the fix's +54% is removing the multi-buffer GEMM serialisation); mature games are env-bound (+3% from the fix) and reach the cap only
with our engine. 171.9K ~ 173K is the same ceiling, not a mislabel.

### E4. Mature 1.1M comparison (Q4), labels verified as in E2
| config | 5.0 as released | 5.0 + fix | 5.0 + fix + our engine | ours | ours vs 5.0+fix |
|---|---|---|---|---|---|
| 512 x h512 | 127.0K (128.1/125.9) | 128.1K | 288.5K | 598.9K (590.9/606.9) | 4.7x |
| 2048 x h128 | 145.5K (145.3/145.7) | 145.5K | 259.8K | 655.0K (662.3/647.6) | 4.5x |
| 2048 x h512 (our target) | cannot run: graph capture/instantiate assert at >=1024 agents x h512 (unpatched binary too) | | | 649.9K | n/a |
nsys at 512 x h512 (5.0 + fix + our engine vs ours): kernel launches 293K vs 128K per epoch, GPU busy 816 vs 385 ms per epoch; 5.0 is
GPU-bound once our engine removes its env cost, so the ~2x trainer factor is GPU work per sample.

### E5. Why ours lost at 15M: grouped Muon (Q3)
Kernel time per epoch, 15M, 5.0 + fix + our engine vs ours: total 2.84 s vs 4.78 s. Ours spends ~1.70 s in grouped Muon (muon_g_gemm
1.50 s = 1,687 calls x 890 us, muon_g_reduce 0.17 s, muon_g_store 0.03 s); 5.0 runs Muon through cuBLAS.
Causal A/B (ours, 15M, mature replay, champion weights): PUF_MUON_GROUPED=1 107.8 / 107.7K (training-only epoch 2.09 s) vs
PUF_MUON_GROUPED=0 (per-matrix cuBLAS, 4 lanes) 239.6 / 239.5K (training-only epoch 0.95 s) = 2.22x.
At 1.1M (2048 x h512) per-matrix Muon cannot run: the training CUDA graph fails to instantiate (~455 updates x many small matrices);
grouped Muon is required there (639.5 / 642.7K; both per-matrix repeats failed the same way). => choose the Muon implementation by matrix size.
15M with cuBLAS Muon vs 5.0: 239.6K vs 113.6K (5.0 + fix) = 2.1x; vs 171.9K (5.0 + fix + our engine, its GPU ceiling) = 1.4x.

### E6. Sampler
| | kernel | launch | per call | GPU ms/epoch |
|---|---|---|---|---|
| 5.0, 1.1M | sample_logits | 1 x 256 (one SM, one thread per row, heads serial) | 136 us | 311 |
| 5.0, 15M | sample_logits | 1 x 256 | 233 us | 518 (18% of its kernel time) |
| ours, 1.1M | sample_logits_heads_par | 128 x 32 (warp per row, lane per head) | 11 us | 31 |
| ours, 15M | sample_logits_heads_par | 128 x 32 | 20 us | 87 |
Not a bottleneck in our stack (<1% of SPS at 1.1M); a large one in 5.0 (likely ~15-20% of its GPU-bound ceiling at 15M; estimate).

## Conclusions (Q5)
1. Mature 1.1M: ours is 4.5-4.7x current 5.0 (engine ~2x x GPU efficiency ~2x); 5.0 cannot run 2048 x h512 at all.
2. 15M shipped config: our stack was slower only because grouped Muon (built for the 1.1M model's small matrices) is 2.2x slower at
   hidden 1024; with cuBLAS Muon ours is 2.1x 5.0 (and 1.4x 5.0's GPU ceiling with our engine). Fix: pick Muon by matrix size.
3. The cuBLAS workspace fix is worth +54-56% in young games and ~3% in mature ones at 15M; it shows 5.0's GPU ceiling (~173K at 15M).
4. Upstreamable wins for 5.0, by size: engine (2.25x mature at 1.1M, +52% mature at 15M), warp-per-row sampler (~15-20% of 5.0's 15M GPU
   ceiling, estimate), workspace fix (merged), and for our own stack the size-based Muon choice.
5. Regime matters: young-vs-young (10-17) understated the gap (2.36x at 1.1M); mature is where 5.0 is weakest.

### E7. Fix x engine interaction (5.0, 15M shipped config, mature replay, champion weights)
| | bundled engine | our engine |
|---|---|---|
| as released (workspace bug) | 109.9K (env 1.62 s, train 2.36 s, GPU 100%) | 112.5K (env 0.53 s, train 2.33 s, GPU 100%) |
| + workspace fix | 113.6K (env 1.58 s, train 1.47 s, GPU 43%: rollout-bound) | 171.9K (env 0.58 s, train 1.52 s, GPU 100%) |
Each alone is worth +2-3%; together +56%. The bug slows 5.0's training (~2.35 -> ~1.5 s/epoch); mature games make the rollout
(env stepping) the second wall; only removing both walls pays. Young games have no env wall, so the fix alone pays there (+54%).
