#!/bin/bash
# Engine step cost on one core, pk_lg, to split the in-trainer step-cost gap: corpus/maturity, rotation set, busy SMT sibling.
G=/puffertank/experiments/nethack-s1-kernel-20261016/gap; X=/puffertank/experiments/nethack-scheduler-20261012
N=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
COMP=/puffertank/experiments/nethack-comprehensive-20261008/actions; CHAMP=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
one() { # tag core A warm steps corpus
  env LD_LIBRARY_PATH=$N SCHED_C=1 SCHED_A=$3 SCHED_GROUPFILL=1 SCHED_SEG=$5 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $2 $X/replay_sched6 128 1 $4 $5 $6 > $G/$1.log 2>&1
  echo "$1 core=$2 A=$3 warm=$4 steps=$5 $(grep -oE 'sps=[0-9.]+|obs=[0-9a-f]+|turns=[0-9]+' $G/$1.log | tr '\n' ' ')" >> $G/GAP.txt
}
for core in 4 24; do
  one comp_a16_c$core $core 16 4096 8192 $COMP
  one champ_a16_c$core $core 16 20480 8192 $CHAMP
  one champ_a96_c$core $core 96 20480 8192 $CHAMP
done
# busy SMT sibling: the same P-core run on thread 4 while thread 5 runs a second copy
( one champ_a16_smtpair_t5 5 16 20480 8192 $CHAMP ) & one champ_a16_smtpair_t4 4 16 20480 8192 $CHAMP; wait
echo GAP_DONE >> $G/GAP.txt
