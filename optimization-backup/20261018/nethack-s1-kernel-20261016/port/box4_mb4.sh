#!/bin/bash
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
for r in 1 2 3 4; do for e in k4cflmb3 k4cflmb3mb4 k4cflmb2; do L=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_$e/build
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 /puffertank/experiments/nethack-headroom-20261015/replay_pkA 2048 24 8192 2048 /puffertank/experiments/nethack-comprehensive-20261008/actions > /puffertank/experiments/nethack-s1-kernel-20261016/port/box4b_${e}_$r.log 2>&1
  echo "BOX4 $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' /puffertank/experiments/nethack-s1-kernel-20261016/port/box4b_${e}_$r.log | tr '\n' ' ')" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/BOX4b.txt; done; done
python3 - <<'PY'
import re, collections, statistics as st
R = collections.defaultdict(list)
for l in open('/puffertank/experiments/nethack-s1-kernel-20261016/port/BOX4b.txt'):
    m = re.match(r'BOX4 (\S+) rep\d+\s+sps=([\d.]+)', l)
    if m: R[m.group(1)].append(float(m.group(2)))
b = st.mean(R['k4cflmb3'])
for e in ('k4cflmb3', 'k4cflmb3mb4', 'k4cflmb2'): print(f'{e} {st.mean(R[e]):,.0f} (sd {st.pstdev(R[e]):,.0f}) {100 * (st.mean(R[e]) / b - 1):+.2f}% vs mb3')
PY
