#!/bin/bash
# record the live-policy action corpus (landed engine, seed 901, 150 epochs) after the c6 measurement, then check its replay:
# landed vs fo+fe engine (best5) and vs c6 in the replay harness (final obs hash over 4 buffers x 32 games, all recorded steps)
R=/puffertank/experiments/nethack-s1-kernel-20261016/livecorpus; T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt; N=/puffertank/experiments/nethack-engine-lines-20261014/engines
until grep -q MEASURE_C6_DONE $LOG; do sleep 20; done
rm -rf /puffertank/experiments/nethack-24h-20261009/runs/rec901_landed
(cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $T/rec901.json > $R/record.log 2>&1)
ls -la $R/actions >> $R/record.log
echo "[$(date -u +%T)] live corpus recorded: $(ls -la $R/actions | awk 'NR>1{printf "%s %s; ", $9, $5}')" >> $LOG
echo RECORD_DONE >> $LOG
