#!/bin/bash
# Monster-turn deep map on the current engine (v2.3f): debug twin, perf (cycles + precise mispredicts + front-end), callgrind per line
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; L=$A/stage_mturn.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
while ! grep -q SMT_ECORE_DONE $A/smt_ecore.log 2>/dev/null; do sleep 15; done
echo "mturn start $(date -u +%T)" > $L
cd $N && python3 build_pgo.py mt2pgo_g -g > $A/pgo_g_mturn.build.out 2>&1; echo "twin rc=$? $(grep 'PGO READY' $A/pgo_g_mturn.build.out | cut -c1-40) $(date -u +%T)" >> $L
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
req() { printf "PATTERN='replay_perfg 256'\nMODE='record'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" "$2" > $D/requests/${k}_$1.req.tmp && mv $D/requests/${k}_$1.req.tmp $D/requests/${k}_$1.req
  env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_perfg 256 1 4096 16384 $ACT > $A/$1.run.log 2>&1
  t=0; while [ ! -f $D/done/${k}_$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  $PERF script -i $D/results/$1.data -F event,ip,sym,symoff,dso,period > $A/$1.script.txt 2>/dev/null
  echo "$1: $(grep -oE ' sps=[0-9.]+' $A/$1.run.log) samples $(wc -l < $A/$1.script.txt) $(date -u +%T)" >> $L; k=$((k+1)); }
req mt_br 'cycles:u,br_misp_retired.all_branches:upp,br_inst_retired.cond:upp'
req mt_fe 'frontend_retired.dsb_miss:upp,frontend_retired.l1i_miss:upp,cycles:u'
env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
  valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=$A/mt_cg.out $A/replay_cgt 64 1 4096 512 $ACT > $A/mt_cg.log 2>&1
echo "callgrind rc=$? $(grep Collected $A/mt_cg.log) $(date -u +%T)" >> $L
echo MTURN_DONE >> $L
