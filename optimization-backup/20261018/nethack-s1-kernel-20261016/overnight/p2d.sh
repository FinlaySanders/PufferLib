#!/bin/bash
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v68p
echo "== phase 2d (slot count confirmation) start $(date -u +%T)" >> $OVT
for v in "d_base_a|" "d_sl2a|PUF_SCHED_SLOTS=2" "d_sl1a|PUF_SCHED_SLOTS=1" "d_base_b|" "d_sl2b|PUF_SCHED_SLOTS=2" "d_sl1b|PUF_SCHED_SLOTS=1" "d_sl2c|PUF_SCHED_SLOTS=2" "d_base_c|" "d_sl2lag2a|PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0" "d_sl2w150|PUF_SCHED_SLOTS=2 PUF_SCHED_WINDOW_US=150" "d_base_d|" "d_sl2lag2b|PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0" "d_sl2w250|PUF_SCHED_SLOTS=2 PUF_SCHED_WINDOW_US=250" "d_sl1lag2|PUF_SCHED_SLOTS=1 PUF_SCHED_LAG_K=2.0" "d_base_e|"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
done
echo P2D_DONE >> $OVT
