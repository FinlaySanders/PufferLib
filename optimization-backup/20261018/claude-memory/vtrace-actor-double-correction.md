---
name: vtrace-actor-double-correction
description: puff_advantage with vtrace=1 feeds the rho-weighted critic residual to the PPO surrogate, so the actor gets ratio x min(ratio, rho_clip); handoff patch + kernel check exist
metadata:
  type: project
---

2026-10-11: src/algo.cu puff_advantage emits one quantity (critic residual A_v = ρδ + γλc(1-d)A_v') used as both return and PG advantage. With vtrace=1 the importance buffer IS the PPO ratio (same minibatch forward), so A_v = min(ratio, ρ̄) × A_pg and the PPO loss multiplies by ratio again: the IS correction for the sampled action is applied twice (IMPALA applies ρ_s once; PPO's ratio replaces it). Critic target is correct. Bias is directional: good actions the policy drifted away from get recovery force × ratio (uncapped on the positive-advantage side). Sample Factory does the same. vtrace defaults to 0 everywhere, so no run was affected. User raised it with the maintainer.

Handoff: /puffertank/experiments/vtrace-actor-fix-20261011/ (README, vtrace_actor_fix.patch two-accumulator kernel, test_vtrace_kernel.cu old-vs-new-vs-double reference, PASS bf16+float, vtrace=0 path bit-identical). Backed up at optimization-backup/20261011/vtrace-actor-fix on branch backup/nethack-optimizations-20261008 (pushed, 48e21dd1).

**Why:** the puff_advantage family was meant as a generalisation of GAE and V-trace; it is for the critic target, not for the actor.
**How to apply:** never enable vtrace=1 on the shipped kernel for a learning claim; if the fix lands, it needs a paired-seed A/B first (existing V-trace users are tuned to the double factor). See [[pufferl-off-limits]], [[nethack-optimization-backup]].
