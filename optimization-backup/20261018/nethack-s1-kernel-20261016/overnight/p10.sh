#!/bin/bash
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; D=/puffertank/docker/perf_rot; X=/puffertank/experiments/nethack-scheduler-20261012
N=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg_g/build; CHAMP=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
RECV='cycles:u,cpu_core/mem_load_retired.l3_miss/upp,cpu_core/mem_load_retired.l2_miss/upp'
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
printf "PATTERN='%s'\nMODE='%s'\nEVENTS='%s'\nDURATION='%s'\nDELAY='%s'\n" "replay_sched6 2048 24 10240" record "$RECV" 20 25 > $D/requests/${k}_recg2_rt450.req.tmp && mv $D/requests/${k}_recg2_rt450.req.tmp $D/requests/${k}_recg2_rt450.req
env LD_LIBRARY_PATH=$N SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=450 SCHED_FWD_US=450 $X/replay_sched6 2048 24 10240 16384 $CHAMP > $O/p10_recg2_rt450.log 2>&1
t=0; while [ ! -f $D/done/${k}_recg2_rt450.req ] && [ $t -lt 60 ]; do sleep 2; t=$((t+2)); done
echo "done=$([ -f $D/done/${k}_recg2_rt450.req ] && echo y || echo n)"
