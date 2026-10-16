#!/bin/bash
# retrospective bottom-up deltas for milestone 1: exact instructions + simulated mispredicts, same workload for v1.9, A, B, C (plain libs)
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; E=$P/engines/mt2
X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
while ! grep -q STAGEM1PGO_DONE $P/stage_m1pgo.log 2>/dev/null; do sleep 10; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
c=16; for v in v19 v20A v20B v20C; do
  (env LD_LIBRARY_PATH=$E/build_$v SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=4096 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $c valgrind --tool=callgrind --branch-sim=yes --dump-instr=no --callgrind-out-file=$A/retro_$v.out $X/replay_sched6 8 1 1024 4096 $ACT > $A/retro_$v.log 2>&1) &
  c=$((c+2)); done; wait
for v in v19 v20A v20B v20C; do echo "$v $(grep -oE 'obs=[^ ]+' $A/retro_$v.log) $(callgrind_annotate --show=Ir,Bc,Bcm $A/retro_$v.out 2>/dev/null | grep 'PROGRAM TOTALS' | tr -s ' ')"; done > $A/retro_totals.txt
echo RETRO_DONE >> $A/retro_totals.txt
