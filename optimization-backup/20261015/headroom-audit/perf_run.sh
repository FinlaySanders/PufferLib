#!/bin/bash
# hardware-counter target: rotation 16 on one pinned P-core, 256 games per pass, 3 passes back to back (host perf attaches by pattern)
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 LD_LIBRARY_PATH=/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo/build
for i in 1 2 3; do env SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_perfaud 256 1 4096 16384 $ACT > $A/perf_run_$i.log 2>&1; echo "pass $i $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/perf_run_$i.log | tr '\n' ' ') $(date -u +%T)" >> $A/perf_run.log; done
echo PERF_RUN_DONE >> $A/perf_run.log
