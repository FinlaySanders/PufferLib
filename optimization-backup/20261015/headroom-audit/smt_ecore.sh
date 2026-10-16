#!/bin/bash
# (1) SMT: 24 workers (one per physical core) vs 32 (one per logical CPU, P-core hyperthreads used), kept engine v2.3e, scheduler-study
# protocol, plus the trainer pool harness (replay_poolA, 24 workers) at 0 and 350 us; (2) E-core (cpu 16) single-thread rot16 A/B of the recent items: v2.3c, v2.3d, v2.3e, v2.3f
A=/puffertank/experiments/nethack-headroom-20261015; P=/puffertank/experiments/nethack-monster-turn-plan-20261014; N=/puffertank/experiments/nethack-engine-lines-20261014/engines
X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$A/smt_ecore.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
while ! grep -q STAGEV23F_DONE $P/stage_v23f.log 2>/dev/null; do sleep 15; done
for v in v23c v23d v23e v23f; do mkdir -p $A/allcore_libs/$v; [ -f $N/mt2pgo_$v/build/libnethack.so ] && cp -p $N/mt2pgo_$v/build/libnethack.so $A/allcore_libs/$v/; done
echo "smt/ecore start $(date -u +%T) | $(for v in v23c v23d v23e v23f; do echo -n "$v $(sha256sum $A/allcore_libs/$v/libnethack.so 2>/dev/null | cut -c1-8) "; done)" > $L
run() { env LD_LIBRARY_PATH=$A/allcore_libs/$1 SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=$3 SCHED_FWD_US=$3 \
        $A/replay_pkA 2048 $2 8192 2048 $ACT > $A/smt_$1_w$2_rt$3_$4.log 2>&1
  echo "ALLCORE $1 W$2 rt$3 rep$4 $(grep -oE ' sps=[0-9.]+|busy_sps=[0-9.]+|obs=[^ ]+' $A/smt_$1_w$2_rt$3_$4.log | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2; do for w in 24 32; do run v23e $w 0 $rep; done; done
for w in 24 32; do run v23e $w 350 1; done
prun() { env LD_LIBRARY_PATH=$A/allcore_libs/$1 POOL_FWD_US=$2 $A/replay_poolA 2048 24 8192 2048 $ACT > $A/pool_$1_rt$2_$3.log 2>&1
  echo "POOL $1 W24 rt$2 rep$3 $(grep -oE ' sps=[0-9.]+|env_wall_mean=[^ ]+|obs=[^ ]+' $A/pool_$1_rt$2_$3.log | tr '\n' ' ') $(date -u +%T)" >> $L; }
prun v23e 0 1; prun v23e 350 1; prun v23e 0 2; prun v23e 350 2
erun() { env LD_LIBRARY_PATH=$A/allcore_libs/$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 16 $X/replay_sched6 128 1 4096 16384 $ACT > $A/ecore_$1_$2.log 2>&1
  echo "ECORE $1 rep$2 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $A/ecore_$1_$2.log | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2; do for v in v23c v23d v23e v23f; do [ -f $A/allcore_libs/$v/libnethack.so ] && erun $v $rep; done; done
echo SMT_ECORE_DONE >> $L
