#!/bin/bash
# Phase 2q: env-only follow-ups on the new config (night.env incl. NH_FWD_BRANCH and any 2p flags). With the forward ~50 us shorter,
# slots have headroom: retry window 150 us; stream more rows before the pop (11% of rows are still copied at pop, ~62 us launch->first kernel).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v74d
. $O/night.env
echo "== phase 2q (prefetch thresholds + window; sched_v74d; night: $NIGHT) start $(date -u +%T)" >> $OVT
pf() { grep -E "^SCHED_PREFETCH|^SCHED_INFER" $R/ov_$1/run.log | tail -2 | grep -oE "streamed_frac=[0-9.]+|forward_us=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
for v in "q_base_a|" "q_pf16|PUF_SCHED_PREFETCH=16 PUF_SCHED_PREFETCH_US=25" "q_pf8|PUF_SCHED_PREFETCH=8 PUF_SCHED_PREFETCH_US=15" "q_w150|PUF_SCHED_WINDOW_US=150" "q_base_b|" "q_pf16b|PUF_SCHED_PREFETCH=16 PUF_SCHED_PREFETCH_US=25" "q_pf8b|PUF_SCHED_PREFETCH=8 PUF_SCHED_PREFETCH_US=15" "q_w150b|PUF_SCHED_WINDOW_US=150" "q_base_c|"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; pf "${v%%|*}"
done
echo P2Q_DONE >> $OVT
