#!/bin/bash
# live-policy corpus replay of the current best engine vs landed's hash (19200 steps x 512 games)
L=/puffertank/experiments/nethack-s1-kernel-20261016/livecorpus; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; . $W/BEST.env
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
env LD_LIBRARY_PATH=$N/$BEST_ENGINE/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=19200 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 24 $X/replay_sched6 512 1 0 19200 $L/actions > $L/replay2_$BEST_ENGINE.log 2>&1
h=$(grep -oE 'obs=[0-9a-f]+' $L/replay2_$BEST_ENGINE.log | head -1)
echo "[$(date -u +%T)] live corpus replay $BEST_ENGINE: $h (landed obs=1ba755d9d04abd63) $([ "$h" = obs=1ba755d9d04abd63 ] && echo SAME || echo DIFFERS)" >> $W/LOG.txt
