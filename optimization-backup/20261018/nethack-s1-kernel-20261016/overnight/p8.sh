#!/bin/bash
# Phase 8: price of env step cost in the trainer: PUF_SCHED_STEP_SPIN_US adds a busy-wait (counted as step time) to every step.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. $O/night.env
F="$NIGHT PUF_SCHED_HOT_CAP=16 PUF_SCHED_TRACE=1"
echo "== phase 8 (step-cost price via per-step spin; sched_v79s; final config) start $(date -u +%T)" >> $OVT
st() { grep -E "SCHED_STEPCOST" $R/ov_$1/run.log | tail -1 | cut -c1-150 | sed 's/^/      /' >> $OVT; grep -E "^SCHED_STATS|^SCHED_INFER" $R/ov_$1/run.log | tail -2 | grep -oE "borrow_pct=[0-9.]+|rt_us=[0-9]+|forward_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "s_base_a|" "s_sp2|PUF_SCHED_STEP_SPIN_US=2" "s_sp4|PUF_SCHED_STEP_SPIN_US=4" "s_sp8|PUF_SCHED_STEP_SPIN_US=8" "s_base_b|"; do
  bench "${v%%|*}" "$F ${v#*|}"; st "${v%%|*}"
done
echo P8_DONE >> $OVT
