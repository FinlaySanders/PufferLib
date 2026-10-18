#!/bin/bash
# Phase 7: true SPS ceiling of forward / round-trip work. The replay bench takes actions from the corpus, so the forward can be replaced by a
# mock (PUF_SCHED_MOCK_FORWARD=K dummy kernels of PUF_SCHED_MOCK_ITERS) with copies, scheduling and training unchanged. Sweep the forward length
# (measured as forward_us) and, at a near-zero forward, the batching window -> SPS vs round trip all the way down.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
F="$NIGHT PUF_SCHED_HOT_CAP=16 PUF_SCHED_TRACE=1"
echo "== phase 7 (forward / round-trip ceiling via mock forward; sched_v78e; final config) start $(date -u +%T)" >> $OVT
st() { grep -E "^SCHED_STATS|^SCHED_INFER|^SCHED_GAME" $R/ov_$1/run.log | tail -3 | grep -oE "ring=[0-9.]+|fwd=[0-9.]+|borrow_pct=[0-9.]+|rt_us=[0-9]+|forward_us=[0-9]+|forwards=[0-9]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT
  grep -E "SCHED_STEPCOST" $R/ov_$1/run.log | tail -1 | cut -c1-150 | sed 's/^/      /' >> $OVT; }
M="PUF_SCHED_MOCK_FORWARD=1"
for v in "k_real_a|" "k_m0|$M PUF_SCHED_MOCK_ITERS=64" "k_m30k|$M PUF_SCHED_MOCK_ITERS=30000" "k_m70k|$M PUF_SCHED_MOCK_ITERS=70000" "k_m110k|$M PUF_SCHED_MOCK_ITERS=110000" \
         "k_m0w100|$M PUF_SCHED_MOCK_ITERS=64 PUF_SCHED_WINDOW_US=100" "k_m0w50|$M PUF_SCHED_MOCK_ITERS=64 PUF_SCHED_WINDOW_US=50" "k_m0w20|$M PUF_SCHED_MOCK_ITERS=64 PUF_SCHED_WINDOW_US=20" "k_real_b|"; do
  bench "${v%%|*}" "$F ${v#*|}"; st "${v%%|*}"
done
echo P7_DONE >> $OVT
