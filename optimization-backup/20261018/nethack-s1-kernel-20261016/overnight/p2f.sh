#!/bin/bash
# Phase 2f: main-thread placement (PUF_MAIN_CPU replaces the hard-coded cpu 9 = worker 4's sibling) x slot placement.
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v70m
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"
echo "== phase 2f (main thread placement; sched_v70m; on 2 slots + lag 2.0) start $(date -u +%T)" >> $OVT
for v in "f_best_a|$S2" "f_m1|$S2 PUF_MAIN_CPU=1" "f_m3|$S2 PUF_MAIN_CPU=3" "f_best_b|$S2" \
         "f_m1b|$S2 PUF_MAIN_CPU=1" "f_m15|$S2 PUF_MAIN_CPU=15" "f_m3b|$S2 PUF_MAIN_CPU=3" "f_best_c|$S2"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
  grep -E "SCHED_PCORES" $R/ov_${v%%|*}/run.log | tail -1 | cut -c1-200 | sed 's/^/      /' >> $OVT
done
echo P2F_DONE >> $OVT
