s2/pk1 = the slot predicate of nethack_compute_mask as per-slot bitmasks, written 2026-10-16 against the harness_cohort packer
(replay_sched6's header). Exact: per-step action-mask hash (replay_s2.c MASKHASH=1) 1ed7768edf930bc5 (ZT off) / 16f7b7cc0a725809
(ZT on) on 8 games x 20,480 steps, NH_MASK_ORACLE shadow check silent. NOT NEW: the same structure is P4 in
nethack-monster-turn-plan-20261014/headers_p (2026-10-15), already in the box harness replay_pkA. Kept only as the mask-hash
harness (replay_s2.c, build.sh, build_oracle.sh): the observation hash does not cover the action mask, so any packer change needs
MASKHASH=1 on both sides.
