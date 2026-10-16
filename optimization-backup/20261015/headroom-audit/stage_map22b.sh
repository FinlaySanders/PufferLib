#!/bin/bash
# MAP of the current engine (v2.2b): debug-info PGO twin, host perf record (cycles+mispredicts, then front end), phase and step attribution
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; L=$A/stage_map22b.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
while ! grep -q STAGEV22B_DONE $P/stage_v22b.log 2>/dev/null; do sleep 15; done
echo "map start $(date -u +%T) | stage v2.2b: $(grep -c 'PGO v2.2b rep' $P/stage_v22b.log) PGO reps" > $L
mkdir -p $N/engines/mt2pgo_g_v19/build && [ -f $N/engines/mt2pgo_g_v19/build/libnethack.so ] || cp -p $N/engines/mt2pgo_g/build/libnethack.so $N/engines/mt2pgo_g_v19/build/libnethack.so
cd $N && python3 build_pgo.py mt2pgo_g -g > $A/pgo_g22b_build.out 2>&1; echo "twin build rc=$? $(grep 'PGO READY' $A/pgo_g22b_build.out | cut -c1-60) $(date -u +%T)" >> $L
grep -q "PGO READY" $A/pgo_g22b_build.out || { echo "MAP_DONE (twin build failed)" >> $L; exit 1; }
rec() { # $1 tag  $2 events
  printf "PATTERN='replay_perfg 256'\nMODE='record'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" "$2" > $D/requests/$1.req.tmp && mv $D/requests/$1.req.tmp $D/requests/$1.req
  env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_perfg 256 1 4096 16384 $ACT > $A/$1.run.log 2>&1
  t=0; while [ ! -f $D/done/$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  tag=${1#*_}; $PERF script -i $D/results/$tag.data -F event,ip,sym,symoff,dso > $A/$tag.script.txt 2>/dev/null
  echo "$tag: run $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/$1.run.log | tr '\n' ' ') samples $(wc -l < $A/$tag.script.txt) $(date -u +%T)" >> $L; }
rec 140_map22b_cyc 'cycles:u,br_misp_retired.all_branches:u'
rec 141_map22b_fe 'frontend_retired.dsb_miss:u,frontend_retired.l1i_miss:u'
cd $A && python3 fm_lines2.py map22b_cyc map22b_fe > $A/map22b_fm_lines.txt 2>&1; echo "fast-move table rc=$?" >> $L
cd $A && SCRIPT=map22b_cyc python3 wc_attr2.py cycles > $A/map22b_step_cycles.txt 2>&1; SCRIPT=map22b_cyc python3 wc_attr2.py br_misp_retired.all_branches > $A/map22b_step_misp.txt 2>&1
echo "MAP_DONE $(date -u +%T)" >> $L
