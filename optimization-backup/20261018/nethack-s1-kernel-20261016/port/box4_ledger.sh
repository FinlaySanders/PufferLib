#!/bin/bash
# 4 interleaved box reps of the day's kept engines (best2, best3, best4, best5 if kept) after the vt chain
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; LOG=$W/LOG.txt; O=$W/BOX4d.txt
until grep -q VCS2_CHAIN_DONE $LOG; do sleep 10; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
E="best2 best3 best4"; grep -q 'SUMMARY best5' $LOG && grep -q 'best5 kept' $LOG && E="$E best5"
for r in 1 2 3 4; do for e in $E; do
  env LD_LIBRARY_PATH=$N/pk_$e/build SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 /puffertank/experiments/nethack-headroom-20261015/replay_pkA 2048 24 8192 2048 /puffertank/experiments/nethack-comprehensive-20261008/actions > $W/box4d_${e}_$r.log 2>&1
  echo "BOX4 $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/box4d_${e}_$r.log | tr '\n' ' ')" >> $O; done; done
python3 - $O >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'BOX4 (\S+) rep\d+\s+sps=([\d.]+)', l)
    if m: R[m.group(1)].append(float(m.group(2)))
b = st.mean(R['best2'])
print('BOX4 (4 interleaved reps): ' + ', '.join(f'{e} {st.mean(v):,.0f} (sd {st.pstdev(v):,.0f}, {100*(st.mean(v)/b-1):+.2f}% vs best2)' for e, v in R.items()))
PY
echo BOX4D_DONE >> $LOG
