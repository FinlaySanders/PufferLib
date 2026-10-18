#!/bin/bash
# Phase 2e: keep P-core siblings clean. Slot threads poll at 100% CPU and the main thread (~46%) floats onto P-core siblings.
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v69pf
echo "== phase 2e (sibling hygiene; sched_v69pf) start $(date -u +%T)" >> $OVT
for v in "e_base_a|" "e_main15|PUF_MAIN_CPU=15" "e_s11|PUF_SCHED_SLOTS=2 PUF_SCHED_SLOT_CPUS=1,1" "e_s11m3|PUF_SCHED_SLOTS=2 PUF_SCHED_SLOT_CPUS=1,1 PUF_MAIN_CPU=3" \
         "e_base_b|" "e_s2tp20|PUF_SCHED_SLOTS=2 PUF_SCHED_TPAUSE_US=20" "e_s11m1|PUF_SCHED_SLOTS=2 PUF_SCHED_SLOT_CPUS=1,1 PUF_MAIN_CPU=1" "e_s2m15|PUF_SCHED_SLOTS=2 PUF_MAIN_CPU=15" "e_base_c|"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
  grep -E "SCHED_PCORES" $R/ov_${v%%|*}/run.log | tail -1 | cut -c1-200 | sed 's/^/      /' >> $OVT
done
echo P2E_DONE >> $OVT
