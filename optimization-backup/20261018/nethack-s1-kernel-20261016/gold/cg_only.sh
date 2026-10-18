#!/bin/bash
# callgrind-only gold profile (no perf records): -g PGO twin + callgrind per instruction; safe beside deterministic live runs
# usage: cg_only.sh <tag> <patch>...
K=/puffertank/experiments/nethack-s1-kernel-20261016; N=/puffertank/experiments/nethack-engine-lines-20261014
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training -g"
T=$1; shift; O=$K/gold/$T; mkdir -p $O; d=$N/engines/gold_$T; rm -rf $d; mkdir -p $d; cp -a $SRC $d/source
for p in "$@"; do python3 $p $d/source >> $O/src.log 2>&1 || { echo "PATCH FAILED $p" >> $O/LOG.txt; exit 1; }; done
(cd $N && python3 build_pgo.py gold_$T $FL > $O/pgo.out 2>&1) || { echo "BUILD FAILED" >> $O/LOG.txt; exit 1; }
env LD_LIBRARY_PATH=$d/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 30 \
    valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=$O/cg.out $A/replay_cgt 64 1 4096 512 $ACT > $O/cg_run.log 2>&1
echo PROFILE_DONE >> $O/LOG.txt
