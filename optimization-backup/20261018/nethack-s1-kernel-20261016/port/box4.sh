#!/bin/bash
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
for r in 1 2 3 4; do for e in fl k4cfl; do L=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_$e/build
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 /puffertank/experiments/nethack-headroom-20261015/replay_pkA 2048 24 8192 2048 /puffertank/experiments/nethack-comprehensive-20261008/actions > /puffertank/experiments/nethack-s1-kernel-20261016/port/box4_${e}_$r.log 2>&1
  echo "BOX4 $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' /puffertank/experiments/nethack-s1-kernel-20261016/port/box4_${e}_$r.log | tr '\n' ' ')" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/BOX4.txt; done; done
echo BOX4_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/BOX4.txt
