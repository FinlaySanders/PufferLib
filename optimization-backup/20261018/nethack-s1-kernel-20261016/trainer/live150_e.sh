#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer
until grep -q 'LIVE150_DONE live150_d' $T/LIVE150.txt; do sleep 10; done
$T/live150.sh live150_e
for l in l150cg_hdfe l150cg_mball; do f=/puffertank/experiments/nethack-24h-20261009/runs/$l/run.log
  echo "$l oracle lines: $(grep -c '_ORACLE\|MISMATCH' $f 2>/dev/null)" >> $T/LIVE150.txt
  grep -m5 -E '_ORACLE|MISMATCH' $f >> $T/LIVE150.txt 2>/dev/null; done
echo ORACLE_LIVE_DONE >> $T/LIVE150.txt
