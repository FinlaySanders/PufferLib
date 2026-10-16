#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
env LD_LIBRARY_PATH=$A/engines/wc/build_cg NH_MT2_STATS=$A/wc_census_rot16.txt SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 26 $X/replay_sched6 128 1 4096 16384 $ACT > $A/wc_census_run.log 2>&1
echo "WC_DONE rc=$? $(grep -oE 'obs=[^ ]+|age=[^ ]+' $A/wc_census_run.log | tr '\n' ' ')" >> $A/wc_census_run.log
