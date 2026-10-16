#!/bin/bash
# counter A/B v2.2a vs v2.2b (movers): PGO libs from $1 / $2; one stat request per run, attached after warm-up
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
EV='cycles,instructions,branch-misses,L1-dcache-load-misses,mem_load_retired.l2_miss,mem_load_retired.l3_miss,cycle_activity.stalls_l1d_miss,cycle_activity.stalls_l2_miss,ld_blocks.store_forward'
k=150
for rep in 1 2; do for v in a:$1 b:$2; do n=${v%%:*}; lib=${v#*:}; tag=m3${n}_r$rep
  printf "PATTERN='replay_pM3%s 256'\nMODE='stat'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" $n "$EV" > $D/requests/${k}_$tag.req.tmp && mv $D/requests/${k}_$tag.req.tmp $D/requests/${k}_$tag.req; k=$((k+1))
  env LD_LIBRARY_PATH=$lib SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_pM3$n 256 1 4096 16384 $ACT > $A/hw_$tag.log 2>&1
  echo "$tag $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/hw_$tag.log | tr '\n' ' ')" >> $A/hw_m3.log; done; done
echo HW_M3_DONE >> $A/hw_m3.log
