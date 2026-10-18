#!/bin/bash
# Phase 2w: borrowing policy at the night config (27% of steps are borrowed at +20-35% cost): same-L2-cluster borrow preference
# (E-core clusters of 4 share an L2) and the adaptive hot-set cap (HOT_CAP=0: cap = hot_k x round trip / step).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2w (cluster borrow + adaptive hot cap; sched_v78e) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS" $R/ov_$1/run.log | tail -1 | grep -oE "borrow_pct=[0-9.]+|cap_mean=[0-9.]+|rt_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "w_base_a|" "w_cl_a|PUF_SCHED_CLUSTER=1" "w_ad_a|PUF_SCHED_HOT_CAP=0" "w_base_b|" "w_cl_b|PUF_SCHED_CLUSTER=1" "w_ad15|PUF_SCHED_HOT_CAP=0 PUF_SCHED_HOT_K=1.5" "w_base_c|"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; st "${v%%|*}"
done
echo P2W_DONE >> $OVT
