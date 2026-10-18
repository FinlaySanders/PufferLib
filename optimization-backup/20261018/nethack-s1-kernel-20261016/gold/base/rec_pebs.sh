#!/bin/bash
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
cp -p /puffertank/experiments/nethack-scheduler-20261012/replay_sched6 /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/replay_grec3
k=$(( $(ls /puffertank/docker/perf_rot/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
printf "PATTERN='replay_grec3 256'\nMODE='record'\nEVENTS='br_misp_retired.all_branches:upp,frontend_retired.dsb_miss:upp'\nDURATION='45'\nDELAY='40'\n" > /puffertank/docker/perf_rot/requests/${k}_gbase_rec3.req.tmp && mv /puffertank/docker/perf_rot/requests/${k}_gbase_rec3.req.tmp /puffertank/docker/perf_rot/requests/${k}_gbase_rec3.req
env LD_LIBRARY_PATH=/puffertank/experiments/nethack-engine-lines-20261014/engines/gold_base/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/replay_grec3 256 1 4096 16384 /puffertank/experiments/nethack-comprehensive-20261008/actions > /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/run_rec3.log 2>&1
t=0; while [ ! -f /puffertank/docker/perf_rot/done/${k}_gbase_rec3.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
/usr/lib/linux-tools/7.0.0-29-generic/perf script -i /puffertank/docker/perf_rot/results/gbase_rec3.data -F event,ip,sym,symoff,dso,period > /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/rec3.script.txt 2>/dev/null
echo "rec3 recorded $(grep -oE 'sps=[^ ]+' /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/run_rec3.log | tail -1) $(date -u +%T) lines $(wc -l < /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/rec3.script.txt)" >> /puffertank/experiments/nethack-s1-kernel-20261016/gold/base/LOG.txt
