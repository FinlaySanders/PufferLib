#!/bin/bash
# -g twins of base (v2.4a) and k4 with the session flags, then host perf record of cycles + branch misses on each (P-core cpu 2)
K=/puffertank/experiments/nethack-s1-kernel-20261016; N=/puffertank/experiments/nethack-engine-lines-20261014; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf
SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training -g"
for v in base k4; do d=$N/engines/brg_$v; rm -rf $d; mkdir -p $d; cp -a $SRC $d/source
  [ $v = k4 ] && python3 $K/port/patch_k4.py $d/source > /dev/null
  (cd $N && python3 build_pgo.py brg_$v $FL > $K/brmiss/pgo_$v.out 2>&1) || { echo "BUILD FAILED $v" >> $K/brmiss/LOG.txt; exit 1; }
  echo "built $v $(grep 'PGO READY' $K/brmiss/pgo_$v.out | awk '{print $4}' | cut -c1-8)" >> $K/brmiss/LOG.txt; done
for v in base k4; do cp -p $X/replay_sched6 $K/brmiss/replay_br$v
  k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
  printf "PATTERN='replay_br%s 256'\nMODE='record'\nEVENTS='cycles:u,br_misp_retired.all_branches:u'\nDURATION='45'\nDELAY='40'\n" $v > $D/requests/${k}_br_$v.req.tmp && mv $D/requests/${k}_br_$v.req.tmp $D/requests/${k}_br_$v.req
  env LD_LIBRARY_PATH=$N/engines/brg_$v/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $K/brmiss/replay_br$v 256 1 4096 16384 $ACT > $K/brmiss/run_$v.log 2>&1
  t=0; while [ ! -f $D/done/${k}_br_$v.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  $PERF script -i $D/results/br_$v.data -F event,ip,sym,symoff,dso,period > $K/brmiss/br_$v.script.txt 2>/dev/null
  echo "recorded $v $(grep -oE 'sps=[^ ]+' $K/brmiss/run_$v.log | tail -1)" >> $K/brmiss/LOG.txt; done
echo BR_DONE >> $K/brmiss/LOG.txt
