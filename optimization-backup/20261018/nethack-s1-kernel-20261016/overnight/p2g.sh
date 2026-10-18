#!/bin/bash
# Phase 2g: games per worker (agents) at the best config. Fewer games -> shorter revisit interval -> warmer state?
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v70m
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 PUF_SCHED_TRACE=1"
echo "== phase 2g (agents per worker; sched_v70m, 2 slots + lag 2.0) start $(date -u +%T)" >> $OVT
for v in "a2048a|2048" "a1024a|1024" "a1536a|1536" "a2048b|2048" "a1024b|1024" "a1536b|1536" "a1280|1280"; do
  bench_a "${v%%|*}" "$S2" "${v#*|}"
done
echo P2G_DONE >> $OVT
