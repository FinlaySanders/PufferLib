#!/bin/bash
# Phase 2z: hot cap now effective (2y: cap 8 borrow 42% -1.3%, cap 16 borrow 10% +0.8%): cap 16/20/24 and cap 16 + cluster borrowing, repeats.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2z (hot cap 16-24 + cluster; sched_v78e) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS" $R/ov_$1/run.log | tail -1 | grep -oE "borrow_pct=[0-9.]+|cap_mean=[0-9.]+|rt_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "z_base_a|" "z_c16_a|PUF_SCHED_HOT_CAP=16" "z_c20_a|PUF_SCHED_HOT_CAP=20" "z_c16cl_a|PUF_SCHED_HOT_CAP=16 PUF_SCHED_CLUSTER=1" "z_base_b|" "z_c24|PUF_SCHED_HOT_CAP=24" "z_c16_b|PUF_SCHED_HOT_CAP=16" "z_c16cl_b|PUF_SCHED_HOT_CAP=16 PUF_SCHED_CLUSTER=1" "z_c20_b|PUF_SCHED_HOT_CAP=20" "z_base_c|"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; st "${v%%|*}"
done
echo P2Z_DONE >> $OVT
