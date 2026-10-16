#!/bin/bash
# re-census after the branch program items: debug twin of the current source, precise branch + front-end records, topdown L2
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; T=${1:-c2}; L=$A/stage_census_$T.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
W=${2:-}; [ -n "$W" ] && while ! grep -q "$W" $P/stage_v23b.log 2>/dev/null; do sleep 15; done
echo "census $T start $(date -u +%T)" > $L
cd $N && python3 build_pgo.py mt2pgo_g -g > $A/pgo_g_$T.build.out 2>&1; echo "twin rc=$? $(grep 'PGO READY' $A/pgo_g_$T.build.out | cut -c1-40)" >> $L
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
req() { printf "PATTERN='replay_perfg 256'\nMODE='%s'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" "$2" "$3" > $D/requests/${k}_$1.req.tmp && mv $D/requests/${k}_$1.req.tmp $D/requests/${k}_$1.req
  env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_perfg 256 1 4096 16384 $ACT > $A/$1.run.log 2>&1
  t=0; while [ ! -f $D/done/${k}_$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  [ "$2" = record ] && $PERF script -i $D/results/$1.data -F event,ip,sym,symoff,dso,period > $A/$1.script.txt 2>/dev/null
  echo "$1: $(grep -oE ' sps=[^ ]+' $A/$1.run.log) $(date -u +%T)" >> $L; k=$((k+1)); }
req ${T}_td2 stat 'instructions -M TopdownL2'
req ${T}_br record 'br_misp_retired.all_branches:upp,br_inst_retired.cond:upp,cycles:u'
cd $A && STEPS=$(grep -oE 'sps=[0-9.]+' $A/${T}_br.run.log | cut -d= -f2 | awk '{print $1*45}') TOPN=50 python3 bf_branches.py ${T}_br > $A/${T}_branches.txt 2>&1
cd $A && SCRIPT=${T}_br python3 wc_attr2.py cycles > $A/${T}_step_cycles.txt 2>&1
echo "CENSUS_DONE $(date -u +%T)" >> $L
