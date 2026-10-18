#!/bin/bash
# Phase 2j: price the round trip. Returned actions are held back PUF_SCHED_DELAY_US before their games become ready (timing only, exact):
# the SPS slope vs added delay bounds what a faster forward (green partition, persistent kernel) can buy.
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v72d
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 PUF_SCHED_TRACE=1"
echo "== phase 2j (round-trip price, PUF_SCHED_DELAY_US; sched_v72d) start $(date -u +%T)" >> $OVT
rt() { grep -E "^SCHED_STATS|^SCHED_GAME|^SCHED_INFER" $R/ov_$1/run.log | tail -3 | grep -oE "rt_us=[0-9]+|hot_set_mean=[0-9.]+|ring=[0-9.]+|fwd=[0-9.]+|ready=[0-9.]+|forward_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "j_base_a|" "j_d100|PUF_SCHED_DELAY_US=100" "j_d200|PUF_SCHED_DELAY_US=200" "j_base_b|" "j_d50|PUF_SCHED_DELAY_US=50" "j_d100b|PUF_SCHED_DELAY_US=100" "j_d300|PUF_SCHED_DELAY_US=300" "j_base_c|"; do
  bench "${v%%|*}" "$S2 ${v#*|}"; rt "${v%%|*}"
done
echo P2J_DONE >> $OVT
