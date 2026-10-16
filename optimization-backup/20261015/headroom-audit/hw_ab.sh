#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; E=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
for v in A B; do env LD_LIBRARY_PATH=$E/build_v20$v SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_p$v 256 1 4096 16384 $ACT > $A/hw_ab_$v.log 2>&1; echo "$v $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/hw_ab_$v.log | tr '\n' ' ')" >> $A/hw_ab.log; done
echo HW_AB_DONE >> $A/hw_ab.log
