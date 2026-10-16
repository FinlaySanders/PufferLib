#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$A/pk_ab2.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "packer A/C start (PA+PC) $(date -u +%T) lib $(sha256sum $A/pklib/libnethack.so | cut -c1-8)" > $L
for rep in 1 2 3; do for n in A C; do
  env LD_LIBRARY_PATH=$A/pklib SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $A/replay_pk$n 128 1 4096 16384 $ACT > $A/pk_ab2_${n}_$rep.log 2>&1
  echo "pk$n rep$rep $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/pk_ab2_${n}_$rep.log | tr '\n' ' ') $(date -u +%T)" >> $L; done; done
echo PK_AB2_DONE >> $L
