#!/bin/bash
# after the replay check: build replay_div, per-game running hashes for landed / fo-only / fe engines on the live corpus,
# first diverging game per engine, then that game's per-step hashes -> first diverging step
D=/puffertank/experiments/nethack-s1-kernel-20261016/livecorpus; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; R=/puffertank/experiments/nethack-engine-scaling-20261010
until grep -q REPLAY_CHECK_DONE $LOG; do sleep 20; done
ENG=$N/fastnle_ade
INC="-I$R/harness_cohort -I$R/harness_cohort/source/src -I$R/harness_cohort/source/ocean/nethack -I$ENG/source/include -I/puffertank/pufferlib/raylib-5.5_linux_amd64/include -I/usr/local/cuda/include -I/puffertank/pufferlib/vendor/fast-nle/build/_deps/deboost_context-src/include"
cc -O2 -g -pthread -DNVTX_DISABLE $INC $D/replay_div.c -L$ENG/build -lnethack -lm -ldl -o $D/replay_div > $D/div_build.log 2>&1 || { echo "[$(date -u +%T)] replay_div build failed" >> $LOG; echo DIV_DONE >> $LOG; exit 1; }
ST=$(grep -oE 'replaying [0-9]+ steps' $LOG | tail -1 | awk '{print $2}')
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
c=24; for e in fastnle_ade mb_fo pk_k4cflmb2hdfe; do
  env LD_LIBRARY_PATH=$N/$e/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$ST SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $c $D/replay_div 512 1 0 $ST $D/actions > $D/div_$e.log 2>&1 &
  c=$((c+1)); done; wait
for e in mb_fo pk_k4cflmb2hdfe; do
  g=$(python3 - $D/div_fastnle_ade.log $D/div_$e.log <<'PY'
import sys
a = dict(l.split()[1:3] for l in open(sys.argv[1]) if l.startswith('GAME '))
b = dict(l.split()[1:3] for l in open(sys.argv[2]) if l.startswith('GAME '))
d = sorted(int(k) for k in a if a[k] != b.get(k))
print(len(d), d[0] if d else -1, ' '.join(map(str, d[:10])))
PY
)
  echo "[$(date -u +%T)] live corpus divergence $e vs landed: $g (count, first game, first 10)" >> $LOG
  set -- $g; if [ "$2" -ge 0 ] 2>/dev/null; then gm=$2
    for x in fastnle_ade $e; do env TRACEGAME=$gm LD_LIBRARY_PATH=$N/$x/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$ST SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 24 $D/replay_div 512 1 0 $ST $D/actions > $D/trace_${e}_${x}.log 2>&1; done
    s=$(python3 - $D/trace_${e}_fastnle_ade.log $D/trace_${e}_$e.log <<'PY'
import sys
a = [l.split() for l in open(sys.argv[1]) if l.startswith('STEP ')]; b = [l.split() for l in open(sys.argv[2]) if l.startswith('STEP ')]
for x, y in zip(a, b):
    if x[2] != y[2]: print(x[1]); break
else: print('none')
PY
)
    echo "  game $gm first diverging step $s" >> $LOG; fi; done
echo DIV_DONE >> $LOG
