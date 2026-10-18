#!/bin/bash
# Phase 2y: hot cap and P-core ownership weight, now actually overridden (ovlib fix: the template's HOT_CAP=12 / PWEIGHT=1.25 used to come
# after every per-arm override, so all earlier cap/pweight arms were baseline repeats) + cluster borrowing repeats.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2y (hot cap / pweight / cluster, overrides effective; sched_v78e) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS" $R/ov_$1/run.log | tail -1 | grep -oE "borrow_pct=[0-9.]+|cap_mean=[0-9.]+|rt_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; grep -m1 "SCHED ownership" $R/ov_$1/run.log | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "y_base_a|" "y_cl_a|PUF_SCHED_CLUSTER=1" "y_cap8|PUF_SCHED_HOT_CAP=8" "y_cap16|PUF_SCHED_HOT_CAP=16" "y_base_b|" "y_pw10|PUF_SCHED_PWEIGHT=1.0" "y_pw15|PUF_SCHED_PWEIGHT=1.5" "y_ad|PUF_SCHED_HOT_CAP=0" "y_cl_b|PUF_SCHED_CLUSTER=1" "y_base_c|"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; st "${v%%|*}"
done
echo P2Y_DONE >> $OVT
