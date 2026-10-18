#!/bin/bash
# gold profile (callgrind + perf) of the current best exact engine (BEST.env at run time), tag "final"
K=/puffertank/experiments/nethack-s1-kernel-20261016; W=$K/port; . $W/BEST.env
P=""; for p in $BEST_PATCHES; do P="$P $W/patch_$p.py"; done
$K/gold/profile.sh final $P
(cd $K/gold && timeout 900 python3 score.py final > $K/gold/final/score.txt 2>&1)
echo "[$(date -u +%T)] gold profile of $BEST_ENGINE done (gold/final/score.txt)" >> $W/LOG.txt
