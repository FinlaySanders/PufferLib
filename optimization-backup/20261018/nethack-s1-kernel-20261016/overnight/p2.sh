#!/bin/bash
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
echo "== phase 2 start $(date -u +%T)" >> $OVT
for v in "base_a|" "w28|PUF_POOL_WORKERS=28" "hc8|PUF_SCHED_HOT_CAP=8" "base_b|" "w32|PUF_POOL_WORKERS=32" "hc16|PUF_SCHED_HOT_CAP=16" "sl3|PUF_SCHED_SLOTS=3" "base_c|" \
         "lag1|PUF_SCHED_LAG_K=1.0" "pw15|PUF_SCHED_PWEIGHT=1.5" "w150|PUF_SCHED_WINDOW_US=150" "base_d|" "hc6|PUF_SCHED_HOT_CAP=6" "lag2|PUF_SCHED_LAG_K=2.0" "pw1|PUF_SCHED_PWEIGHT=1.0" "w250|PUF_SCHED_WINDOW_US=250" "base_e|"; do
  bench "p2_${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
done
echo P2_DONE >> $OVT
