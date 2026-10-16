#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$A/dup_ab.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "dup A/B start $(date -u +%T)" > $L
run() { env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 128 1 4096 16384 $ACT > $2 2>&1; echo "$3 $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $2 | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2 3; do run $P/engines/mt2/build_v20A $A/dup_base_$rep.log "base(v1.9+A) rep$rep"; run $A/engines/dup/build_g $A/dup_g_$rep.log "gather-twice rep$rep"; run $A/engines/dup/build_t $A/dup_t_$rep.log "tests-twice rep$rep"; done
echo DUP_AB_DONE >> $L
