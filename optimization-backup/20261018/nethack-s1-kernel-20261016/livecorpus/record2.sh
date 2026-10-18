#!/bin/bash
# live-policy action corpus via the per-buffer collector (PUF_ACTION_RECORD is not wired into the PUF_SCHED path), then landed vs pk_c7 replay
R=/puffertank/experiments/nethack-s1-kernel-20261016/livecorpus; T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; LOG=/puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012
rm -rf /puffertank/experiments/nethack-24h-20261009/runs/rec901b_landed $R/actions; mkdir -p $R/actions
(cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $T/rec901b.json > $R/record2.log 2>&1)
echo "[$(date -u +%T)] live corpus (no PUF_SCHED): $(ls -la $R/actions | awk 'NR>3{printf "%s %s; ", $9, $5}') $(grep -E '^DONE' $R/record2.log | tail -1)" >> $LOG
[ -s $R/actions/buf0.bin ] || exit 0
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
sz=$(stat -c %s $R/actions/buf0.bin); FR=$(( sz / (128 * 20 * 4) )); ST=$(( FR / 128 * 128 ))
c=24; for e in fastnle_ade pk_c7; do
  env LD_LIBRARY_PATH=$N/$e/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$ST SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $c $X/replay_sched6 512 1 0 $ST $R/actions > $R/replay2_$e.log 2>&1 &
  c=$((c+1)); done; wait
echo "[$(date -u +%T)] live corpus replay ($FR frames/buffer, $ST steps x 512 games): landed $(grep -oE 'obs=[0-9a-f]+' $R/replay2_fastnle_ade.log | head -1) c7 $(grep -oE 'obs=[0-9a-f]+' $R/replay2_pk_c7.log | head -1)" >> $LOG
