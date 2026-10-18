#!/bin/bash
# causal test: does forward round-trip latency alone make engine steps slower (reuse distance / cache)? box harness, same engine as the trainer runs
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; A=/puffertank/experiments/nethack-headroom-20261015
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
until grep -q V31_BUILT $T/V30.txt 2>/dev/null; do sleep 10; done
for r in 1 2; do for f in 0 300 600 1000; do
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=$f $A/replay_pkA 2048 24 8192 8192 $ACT > $T/rt_f${f}_r$r.log 2>&1
  echo "RT fwd_us=$f rep$r $(grep -oE ' sps=[0-9.]+| busy_sps=[0-9.]+| busy_mean=[0-9.]+| idle_mean=[0-9.]+| borrows=[0-9]+| obs=[^ ]+' $T/rt_f${f}_r$r.log | tr '\n' ' ')" >> $T/RT.txt
done; done
echo RT_DONE >> $T/RT.txt
