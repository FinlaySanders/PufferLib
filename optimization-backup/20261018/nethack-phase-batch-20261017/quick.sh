#!/bin/bash
# phase batching quick A/B, single P-core: C=1 A=16 (box config rotation) vs C=16 A=1 PB=0 vs C=16 A=1 PB=1
P=/puffertank/experiments/nethack-phase-batch-20261017; ENG=${ENG:-/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_c7/build}
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
run() { env LD_LIBRARY_PATH=$ENG SCHED_C=$1 SCHED_A=$2 PB=$3 MASKHASH=1 SCHED_GROUPFILL=1 SCHED_SEG=${STEPS:-4096} SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c ${CPU:-2} $P/replay_pb 128 1 4096 ${STEPS:-4096} $ACT > $P/q_$1_$2_$3_c${CPU:-2}_$4.log 2>&1
  echo "Q C$1 A$2 PB$3 cpu${CPU:-2} rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+|mask=[^ ]+' $P/q_$1_$2_$3_c${CPU:-2}_$4.log | tr '\n' ' ')" >> $P/Q.txt; }
for r in 1 2 3; do run 1 16 0 $r; run 16 1 0 $r; run 16 1 1 $r; done
echo QUICK_DONE >> $P/Q.txt
