#!/bin/bash
# callgrind of the box-packer harness (replay_cgtp, headers_p lineage) on an engine build: instructions per function per agent step
# usage: cg_box.sh <tag> <engine build dir>
O=/puffertank/experiments/nethack-s1-kernel-20261016/ledger; T=$1; L=$2
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
env LD_LIBRARY_PATH=$L SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 30 valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=$O/cg_$T.out /puffertank/experiments/nethack-headroom-20261015/replay_cgtp 64 1 4096 512 /puffertank/experiments/nethack-comprehensive-20261008/actions > $O/cg_$T.log 2>&1
echo CG_BOX_DONE $T >> $O/cg_$T.log
