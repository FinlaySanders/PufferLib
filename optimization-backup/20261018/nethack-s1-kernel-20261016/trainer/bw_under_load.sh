#!/bin/bash
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "idle: $(taskset -c 15 /tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/bwloop 3 | sort -n | awk '{a[NR]=$1} END {print a[int(NR/2)+1]}') GB/s" > /puffertank/experiments/nethack-s1-kernel-20261016/trainer/BWLOAD.txt
for f in 0 600; do
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=$f $A/replay_pkA 2048 24 8192 8192 $ACT > /puffertank/experiments/nethack-s1-kernel-20261016/trainer/bwl_f$f.log 2>&1 &
  hp=$!; sleep 20; taskset -c 15 /tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/bwloop 8 > /puffertank/experiments/nethack-s1-kernel-20261016/trainer/bwl_f$f.bw; wait $hp
  echo "harness fwd_us=$f: $(grep -oE ' sps=[0-9.]+' /puffertank/experiments/nethack-s1-kernel-20261016/trainer/bwl_f$f.log) H2D 1MB median $(sort -n /puffertank/experiments/nethack-s1-kernel-20261016/trainer/bwl_f$f.bw | awk '{a[NR]=$1} END {print a[int(NR/2)+1]}') GB/s (min $(sort -n /puffertank/experiments/nethack-s1-kernel-20261016/trainer/bwl_f$f.bw | head -1))" >> /puffertank/experiments/nethack-s1-kernel-20261016/trainer/BWLOAD.txt
done
echo BWLOAD_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/trainer/BWLOAD.txt
