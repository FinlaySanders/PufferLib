# Persistent inference kernel (pinfer) — design + progress

User 2026-10-17: "build it" (persistent policy kernel). Report SPS BEFORE learning-curve step 3.
Trainer copy: /puffertank/experiments/nethack-scheduler-20261012/trainer/source_cs (build: NVCC_EXTRA="$(cat ../build_flags.txt)" ./build.sh nethack puffer_<label>)
Baseline to beat: 706.0K (sched_v38 + full stack + PUF_MUON_GROUPED=1 PUF_MUON_LANES=1, no proof hash), rollout-bound, round trip ~400-550 us.
Toys: ../persist_toy (mailbox floor 4.5-7.8 us; 8-SM split 12-layer micro-batch 45 us ping-pong, ~75-100 us under load;
SM reservation free for training; CUDA_MODULE_LOADING=EAGER REQUIRED).

## Current inference forward (sync nsys, 39 kernels, ~131 us summed, R=512 rows)
0 sched_pre_kernel (gather per-agent state+rng, FOLD) | 1 cast_rew_term | 2 cast (mask -> rollout) | 3 zero_term_state
4 nh_front_kernel (per row, 256 thr): obs decode -> x_local(648), terr_tf(592), inv_idx/invt_idx/inv_sfeat/inv_out(55x16),
  bl_feats(134), msg_out, lm_tok/lm_gid, li_tok/li_gid, spk_keys/spk_in/spell_idx, concat pass/doorstep/identity parts
5-10 loc: relu(x_local W^T+b) 648->256, 256->256 (loc_out); terr: 592->256, 256->128 (glb_out)
11 entity_fused(0) inventory: inv_out(55x16) -> mv1 16->64 relu -> mv2 64->64 -> summax pool -> concat[1010..]
12 bl: relu 134->64 (bl_out) | 13 nh_concat_kernel (loc_out, glb_out, bl_out, bl_feats, msg_out -> concat)
14 mr: relu(lm_tok 48->16) per token (16 tokens) | 15 entity_fused(1) monster -> concat[1394..] | 16 min_sgate(monster)
17 ir | 18 entity_fused(2) item -> concat[1538..] | 19 min_sgate(item) | 20 entity_fused(3) spell (spk_keys 8x16) -> concat[838..]
21-22 proj: relu(concat(1698) W^T + b) -> 64
23-30 minGRU x4: combined = x W_i^T (64->192); gate: z=sig(g), h~=(hid>=0? hid+0.5 : sig(hid)), h=lerp(state,h~,z), s=sig(p), out=s h+(1-s) x
31-33 decoder: tmp = h lin_w^T (->NH_DEC_PAD), q = h q_w^T (->NH_QDIM), kmat = inv_out k_w^T (per row 55x16 -> 16)
34 rownorm(q heads) | 35 slot logits = exp(tau_h) q_h.k_i / |q_h| | 36 assemble out (B x NH_DEC_OD+1: verbs, slots, dirs, spell dot/4, value)
37 sample_logits_heads (warp per row, Philox per agent, verb eps mix, head_used mask) | 38 sched_post_kernel (scatter state/rng, record)

## Plan
P1 pinfer_batch: all stages as device code in ONE kernel over G blocks (L2 barrier between dependent stages), one micro-batch.
   Test mode: run on the rows of a real slot forward, compare every stage with the current forward's buffers.
P2 persistent loop + per-game pinned mailboxes + worker integration (replaces slot threads) behind PUF_PINFER=1.
P3 SPS vs 706K -> REPORT TO USER. Then learning curves (step 3) only after user sees SPS.

## Progress log
- 2026-10-17: P1 done (sched_v46): pi_forward matches live forward at bf16 rounding on every stage; ~1.4% action rows flip from rounding. Test harness: PUF_PINFER_TEST=N (shadow), PUF_PINFER_DUMP/_AT/_BURST dumps. Per-slot snapshots required (slots run concurrently).
- 2026-10-17 evening: P2 persistent loop runs (v47): 172K SPS, GPU-bound; profile (PUF_PINFER_PROF=1, v48): pre 89 / front 93 / GEMMs ~420 / tail 50 us per 30-row batch. Optimizing.
- v49: correct; 254K SPS at G16; per-batch 520 us; next delta slots / GEMM chains / entity stage.
- v52 (launch bounds 2): 506K at p6g16 async (baseline 706K). Blockers: overlap (regs), mailbox scans (CPU step 35 us async), batch latency ~200 us.
