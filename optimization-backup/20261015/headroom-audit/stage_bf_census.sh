#!/bin/bash
# Branch + front-end census on the current engine (v2.2a PGO debug twin built by stage_map22a): topdown L2/L3, precise mispredict and
# conditional-branch samples (per-branch mispredict rate), precise L1i/DSB miss samples, callgrind code footprint of the measured window
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; L=$A/stage_bf_census.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
while ! grep -q MAP_DONE $A/stage_map22a.log 2>/dev/null; do sleep 15; done
echo "bf census start $(date -u +%T) twin $(sha256sum $N/engines/mt2pgo_g/build/libnethack.so | cut -c1-8)" > $L
req() { # $1 numbered tag  $2 mode  $3 events
  printf "PATTERN='replay_perfg 256'\nMODE='%s'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" "$2" "$3" > $D/requests/$1.req.tmp && mv $D/requests/$1.req.tmp $D/requests/$1.req
  env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_perfg 256 1 4096 16384 $ACT > $A/$1.run.log 2>&1
  t=0; while [ ! -f $D/done/$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  tag=${1#*_}; [ "$2" = record ] && $PERF script -i $D/results/$tag.data -F event,ip,sym,symoff,dso,period > $A/$tag.script.txt 2>/dev/null
  echo "$tag: $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/$1.run.log | tr '\n' ' ') $( [ "$2" = record ] && echo "samples $(wc -l < $A/$tag.script.txt)") $(date -u +%T)" >> $L; }
req 170_bf_td2 stat 'instructions -M TopdownL2'
req 171_bf_td3 stat 'instructions -M TopdownL3'
req 172_bf_br record 'br_misp_retired.all_branches:upp,br_inst_retired.cond:upp'
req 173_bf_fe record 'frontend_retired.l1i_miss:upp,frontend_retired.dsb_miss:upp'
env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
  valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --compress-pos=no --compress-strings=no --callgrind-out-file=$A/bf_cg.out \
  $A/replay_cgt 64 1 4096 512 $ACT > $A/bf_cg.log 2>&1
echo "callgrind rc=$? $(grep -oE 'obs=[^ ]+' $A/bf_cg.log) $(grep Collected $A/bf_cg.log) $(date -u +%T)" >> $L
echo "BF_CENSUS_DONE $(date -u +%T)" >> $L
