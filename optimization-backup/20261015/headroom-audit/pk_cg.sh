#!/bin/bash
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
env LD_LIBRARY_PATH=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/build_v23a SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 30 valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=/puffertank/experiments/nethack-headroom-20261015/pk_cg.out /puffertank/experiments/nethack-headroom-20261015/replay_cgtp 64 1 4096 512 /puffertank/experiments/nethack-comprehensive-20261008/actions > /puffertank/experiments/nethack-headroom-20261015/pk_cg.log 2>&1
echo PK_CG_DONE >> /puffertank/experiments/nethack-headroom-20261015/pk_cg.log
