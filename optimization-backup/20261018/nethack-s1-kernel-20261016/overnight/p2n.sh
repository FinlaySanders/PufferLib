#!/bin/bash
# Phase 2n: with NH_FWD_BRANCH=1 rollouts are faster, so re-find the learner SM count (96 / 104 / 112 / all 128).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v73b
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 NH_FWD_BRANCH=1 PUF_SCHED_TRACE=1"
T() { echo "PUF_GREEN_SM=$((128 - $1)) PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1"; }
echo "== phase 2n (learner SMs with NH_FWD_BRANCH; sched_v73b) start $(date -u +%T)" >> $OVT
fw() { grep -E "^SCHED_INFER" $R/ov_$1/run.log | tail -1 | grep -oE "forward_us=[0-9]+" | sed "s/^/      $1 /" >> $OVT; }
for v in "n_g96a|$(T 96)" "n_g112a|$(T 112)" "n_all_a|" "n_g104a|$(T 104)" "n_g96b|$(T 96)" "n_g112b|$(T 112)" "n_all_b|" "n_g104b|$(T 104)"; do
  bench "${v%%|*}" "$S2 ${v#*|}"; fw "${v%%|*}"
done
echo P2N_DONE >> $OVT
