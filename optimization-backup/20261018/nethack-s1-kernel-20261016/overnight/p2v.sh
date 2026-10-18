#!/bin/bash
# Phase 2v: scheduler knobs at the new operating point (forward ~215 us) + the round-trip price re-measured there (PUF_SCHED_DELAY_US).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2v (knobs + round-trip price at the night config; sched_v78e; night: $NIGHT) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS|^SCHED_INFER" $R/ov_$1/run.log | tail -2 | grep -oE "borrow_pct=[0-9.]+|rt_us=[0-9]+|forward_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "v_base_a|" "v_cap10|PUF_SCHED_HOT_CAP=10" "v_cap8|PUF_SCHED_HOT_CAP=8" "v_d50|PUF_SCHED_DELAY_US=50" "v_base_b|" "v_lag15|PUF_SCHED_LAG_K=1.5" "v_lag25|PUF_SCHED_LAG_K=2.5" "v_d100|PUF_SCHED_DELAY_US=100" "v_base_c|"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; st "${v%%|*}"
done
echo P2V_DONE >> $OVT
