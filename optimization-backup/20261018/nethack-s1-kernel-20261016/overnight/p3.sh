#!/bin/bash
# Phase 3: where cold steps stall. Box harness (2048 champion games, 24 workers, pk_lg), mock round trip 0 vs 450 us; host perf attaches.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; OVT=$O/OV.txt; D=/puffertank/docker/perf_rot; X=/puffertank/experiments/nethack-scheduler-20261012
N=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build; CHAMP=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
STATEV='cpu_core/cycles/u,cpu_core/instructions/u,cpu_core/mem_load_retired.l2_miss/u,cpu_core/mem_load_retired.l3_miss/u,cpu_core/longest_lat_cache.miss/u,cpu_core/dtlb_load_misses.walk_completed/u,cpu_atom/cycles/u,cpu_atom/instructions/u,cpu_atom/mem_load_uops_retired.l2_miss/u,cpu_atom/longest_lat_cache.miss/u,cpu_atom/dtlb_load_misses.walk_completed/u,task-clock'
RECV='cycles:u,cpu_core/mem_load_retired.l3_miss/upp,cpu_core/mem_load_retired.l2_miss/upp'
req() { # tag pattern mode events duration delay
  k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
  printf "PATTERN='%s'\nMODE='%s'\nEVENTS='%s'\nDURATION='%s'\nDELAY='%s'\n" "$2" "$3" "$4" "$5" "$6" > $D/requests/${k}_$1.req.tmp && mv $D/requests/${k}_$1.req.tmp $D/requests/${k}_$1.req
  echo $k
}
box() { # tag rt mode events
  k=$(req $1 'replay_sched6 2048 24' $3 "$4" 20 30)
  env LD_LIBRARY_PATH=$N SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=$2 SCHED_FWD_US=$2 \
    $X/replay_sched6 2048 24 10240 16384 $CHAMP > $O/p3_$1.log 2>&1
  t=0; while [ ! -f $D/done/${k}_$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  echo "   p3 $1 rt=$2 $(grep -oE ' sps=[0-9.]+|busy_sps=[0-9.]+|obs=[^ ]+' $O/p3_$1.log | tr '\n' ' ') perf_done=$([ -f $D/done/${k}_$1.req ] && echo y || echo n)" >> $OVT
}
echo "== phase 3 start $(date -u +%T)" >> $OVT
box st_rt0 0 stat "$STATEV"
box st_rt450 450 stat "$STATEV"
box rec_rt450 450 record "$RECV"
box rec_rt0 0 record "$RECV"
echo P3_DONE >> $OVT
