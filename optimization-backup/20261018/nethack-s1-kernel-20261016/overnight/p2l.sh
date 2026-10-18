#!/bin/bash
# Phase 2l: batching window on the night's config. Ring wait ~ window/2 (110 us at 200) whatever the slot count; 2j prices +100 us rt at -6%.
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v72d
NIGHT="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 PUF_GREEN_SM=32 PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1 PUF_SCHED_TRACE=1"
echo "== phase 2l (batching window on night config; sched_v72d) start $(date -u +%T)" >> $OVT
rt() { grep -E "^SCHED_STATS|^SCHED_GAME|^SCHED_INFER" $R/ov_$1/run.log | tail -3 | grep -oE "rt_us=[0-9]+|ring=[0-9.]+|fwd=[0-9.]+|forwards=[0-9]+|rows_per_forward=[0-9.]+|forward_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "l_w200a|" "l_w100|PUF_SCHED_WINDOW_US=100" "l_w50|PUF_SCHED_WINDOW_US=50" "l_w1|PUF_SCHED_WINDOW_US=1" "l_w200b|" "l_w100b|PUF_SCHED_WINDOW_US=100" "l_s3w50|PUF_SCHED_WINDOW_US=50 PUF_SCHED_SLOTS=3" "l_s3w200|PUF_SCHED_SLOTS=3" "l_cap16|PUF_SCHED_HOT_CAP=16" "l_w200c|" "l_cap20|PUF_SCHED_HOT_CAP=20"; do
  bench "${v%%|*}" "$NIGHT ${v#*|}"; rt "${v%%|*}"
done
echo P2L_DONE >> $OVT
