#!/bin/bash
# after the phase-batch probe: full gold profile (callgrind + perf cycles/misses/front end) of the current best pk_c7
K=/puffertank/experiments/nethack-s1-kernel-20261016; W=$K/port
until grep -q QUICK_DONE /puffertank/experiments/nethack-phase-batch-20261017/Q.txt 2>/dev/null; do sleep 10; done
P=""; for p in unfo k4c fl mb2 hd em gs ds2 ns2 dc xt vcs2 tm fo2; do P="$P $W/patch_$p.py"; done
$K/gold/profile.sh c7 $P
echo "[$(date -u +%T)] gold c7 full profile done (cycles per phase for the kernel floor)" >> $W/LOG.txt
