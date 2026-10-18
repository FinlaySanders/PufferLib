#!/bin/bash
# 06:00 UTC: stop the rounds queue, wait for the running round, then measure the best exact engine (engine vs landed + PufferLib 5.0 grid)
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
until [ "$(date -u +%H%M)" -ge 0600 ] && [ "$(date -u +%H)" -lt 12 ]; do sleep 60; done
echo ROUNDS_STOP >> $W/ROUNDS2.txt
echo "[$(date -u +%T)] morning chain: ROUNDS_STOP queued; waiting for rounds2 to finish" >> $LOG
until grep -q ROUNDS2_DONE $LOG; do sleep 20; done
. $W/BEST.env
nohup $W/measure_best.sh $BEST_ENGINE > $W/measure_best.nohup.log 2>&1 &
sleep 5; echo "[$(date -u +%T)] morning chain: measuring $BEST_ENGINE" >> $LOG; echo MEASURE_GO >> $LOG
