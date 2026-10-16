#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
for v in a:mt2pgo_v20A b:mt2pgo; do n=${v%%:*}; lib=${v#*:}; env LD_LIBRARY_PATH=$N/engines/$lib/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_pM2$n 256 1 4096 16384 $ACT > $A/m2why_hw_$n.log 2>&1; done
echo M2WHY_HW_DONE > $A/m2why_hw.done
