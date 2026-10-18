#!/bin/bash
# Phase 7b: near-zero mock forward (clean point) with the hot set re-sized for the shorter round trip, and shorter batching windows.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
F="$NIGHT PUF_SCHED_TRACE=1"
echo "== phase 7b (near-zero forward: hot set + window; sched_v78e) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS|^SCHED_INFER|^SCHED_GAME" $R/ov_$1/run.log | tail -3 | grep -oE "ring=[0-9.]+|fwd=[0-9.]+|borrow_pct=[0-9.]+|rt_us=[0-9]+|hot_set_mean=[0-9.]+|forward_us=[0-9]+|forwards=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT
  grep -E "SCHED_STEPCOST" $R/ov_$1/run.log | tail -1 | cut -c1-150 | sed 's/^/      /' >> $OVT; }
M="PUF_SCHED_MOCK_FORWARD=1 PUF_SCHED_MOCK_ITERS=64"
for v in "k_m0c16|$M PUF_SCHED_HOT_CAP=16" "k_m0c12|$M PUF_SCHED_HOT_CAP=12" "k_m0c10|$M PUF_SCHED_HOT_CAP=10" "k_m0c8|$M PUF_SCHED_HOT_CAP=8" \
         "k_m0w100|$M PUF_SCHED_HOT_CAP=16 PUF_SCHED_WINDOW_US=100" "k_m0w50|$M PUF_SCHED_HOT_CAP=16 PUF_SCHED_WINDOW_US=50" "k_m0w50c10|$M PUF_SCHED_HOT_CAP=10 PUF_SCHED_WINDOW_US=50" \
         "k_real_b|PUF_SCHED_HOT_CAP=16"; do
  bench "${v%%|*}" "$F ${v#*|}"; st "${v%%|*}"
done
echo P7_DONE >> $OVT
