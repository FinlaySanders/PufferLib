#!/bin/bash
# phase batching on the 24-worker box (18 s windows, 3 alternated reps): C=1 (box config) vs C=16 PB=0 vs C=16 PB=1, engine pk_c7
P=/puffertank/experiments/nethack-phase-batch-20261017; ENG=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_c7/build
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
for r in 1 2 3; do for cfg in "1 0" "16 0" "16 1"; do set -- $cfg
  env LD_LIBRARY_PATH=$ENG SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=$1 PB=$2 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 $P/replay_pb 2048 24 8192 8192 $ACT > $P/box_C$1_PB$2_$r.log 2>&1
  echo "BOXPB C$1 PB$2 rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $P/box_C$1_PB$2_$r.log | tr '\n' ' ')" >> $P/BOXPB.txt; done; done
python3 - $P/BOXPB.txt <<'PY' >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
import re, sys, collections, statistics as st
R = collections.defaultdict(list); H = collections.defaultdict(set)
for l in open(sys.argv[1]):
    m = re.match(r'BOXPB (C\d+ PB\d) rep\d+\s+sps=([\d.]+)', l); h = re.search(r'obs=(\S+)', l)
    if m: R[m.group(1)].append(float(m.group(2)))
    if m and h: H[m.group(1)].add(h.group(1)[:8])
b = st.mean(R['C1 PB0']) if R['C1 PB0'] else None
print('BOX PB (24 workers, 18 s, pk_c7): ' + ', '.join(f'{k} {st.mean(v):,.0f} ({100*(st.mean(v)/b-1):+.2f}%) {sorted(H[k])}' for k, v in R.items() if b))
PY
