#!/bin/bash
# all-core env-side throughput (scheduler-study protocol): 2048 games, 24 workers pinned one per physical core, warm 8192 / measure 2048
# decisions per game, mature corpus, harness with the current packer header (replay_pkA); zero-latency bound and a 350 us round trip
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; N=/puffertank/experiments/nethack-engine-lines-20261014/engines
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$A/allcore.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
while ! grep -q STAGEV23D_DONE $P/stage_v23d.log 2>/dev/null; do sleep 10; done
mkdir -p $A/allcore_libs/landed $A/allcore_libs/v23c $A/allcore_libs/v23d
cp -p $N/fastnle_ade/build/libnethack.so $A/allcore_libs/landed/; cp -p $N/mt2pgo_v23c/build/libnethack.so $A/allcore_libs/v23c/; cp -p $N/mt2pgo/build/libnethack.so $A/allcore_libs/v23d/
echo "allcore start $(date -u +%T) | $(for e in landed v23c v23d; do echo -n "$e $(sha256sum $A/allcore_libs/$e/libnethack.so | cut -c1-8) "; done)" > $L
run() { env LD_LIBRARY_PATH=$A/allcore_libs/$1 SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=$2 SCHED_FWD_US=$2 \
        $A/replay_pkA 2048 24 8192 2048 $ACT > $A/allcore_$1_$2_$3.log 2>&1
  echo "$1 rt$2 rep$3 $(grep -oE ' sps=[0-9.]+|busy_sps=[0-9.]+|obs=[^ ]+' $A/allcore_$1_$2_$3.log | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2; do for e in landed v23c v23d; do run $e 0 $rep; done; done
for e in landed v23d; do run $e 350 1; done
echo ALLCORE_DONE >> $L
