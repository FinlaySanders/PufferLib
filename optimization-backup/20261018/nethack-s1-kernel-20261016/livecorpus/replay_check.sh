#!/bin/bash
# replay the live corpus (4 buffers x 128 recorded games, all recorded steps) through several engines; equal final obs hash = same games
R=/puffertank/experiments/nethack-s1-kernel-20261016/livecorpus; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012
until grep -q RECORD_DONE $LOG; do sleep 20; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
sz=$(stat -c %s $R/actions/buf0.bin)
fb=$(python3 - $sz <<'PY'
import sys
sz = int(sys.argv[1])
for na in (20, 21, 19, 22, 18, 24, 16):
    fr = sz / (128 * na * 4)
    if fr == int(fr): print(na, int(fr)); break
PY
)
set -- $fb; NA=$1; FR=$2; ST=$(( FR / 128 * 128 ))
echo "[$(date -u +%T)] live corpus: $FR frames per buffer (NUM_ATNS $NA); replaying $ST steps x 512 games" >> $LOG
c=24; for e in fastnle_ade pk_best5 mb_fo pk_k4cflmb2hdfe pk_c6; do
  env LD_LIBRARY_PATH=$N/$e/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$ST SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $c $X/replay_sched6 512 1 0 $ST $R/actions > $R/replay_$e.log 2>&1 &
  c=$((c+1)); done; wait
for e in fastnle_ade pk_best5 mb_fo pk_k4cflmb2hdfe pk_c6; do echo "  replay $e: $(grep -oE 'obs=[0-9a-f]+' $R/replay_$e.log | head -1) $(grep -ciE 'assert|abort|error' $R/replay_$e.log) errors" >> $LOG; done
echo REPLAY_CHECK_DONE >> $LOG
