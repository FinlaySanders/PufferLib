#!/bin/bash
# box A/B with the long-window protocol (warm 8192, 8192 measured steps, alternated reps): box_long.sh <tag> <reps> <label:harness:engine_build>...
E=/puffertank/experiments/nethack-s2-sweep-20261016; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
T=$1; R=$2; shift 2; O=$E/BOXL_$T.txt
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
for r in $(seq 1 $R); do for a in "$@"; do IFS=: read lab h eng <<< "$a"
  env LD_LIBRARY_PATH=$eng SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 $h 2048 24 8192 8192 $ACT > $E/boxl_${T}_${lab}_$r.log 2>&1
  echo "BOXL $lab rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $E/boxl_${T}_${lab}_$r.log | tr '\n' ' ')" >> $O; done; done
python3 - $O $T >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'BOXL (\S+) rep\d+\s+sps=([\d.]+)', l)
    if m: R[m.group(1)].append(float(m.group(2)))
ks = list(R); b = st.mean(R[ks[0]])
print(f'BOXL {sys.argv[2]} (18 s window): ' + ', '.join(f'{k} {st.mean(v):,.0f} (sd {st.pstdev(v):,.0f}, {100*(st.mean(v)/b-1):+.2f}%)' for k, v in R.items()))
PY
echo "BOXL_DONE $T" >> $LOG
