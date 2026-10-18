#!/bin/bash
# timing-only A/B of two existing engine builds: timing.sh TAG LIBA LIBB [PREPS] [EREPS]; P-core cpu 2, E-core cpu 16, interleaved
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
T=$1; LA=$2; LB=$3; PR=${4:-3}; ER=${5:-2}; AB=$W/T_$T.txt
run() { env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $3 $X/replay_sched6 128 1 4096 16384 $ACT > $W/t_${T}_$2_c$3_$4.log 2>&1
  echo "T $2 cpu$3 rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/t_${T}_$2_c$3_$4.log | tr '\n' ' ')" >> $AB; }
for r in $(seq 1 $PR); do run $LA a 2 $r; run $LB b 2 $r; done
for r in $(seq 1 $ER); do run $LA a 16 $r; run $LB b 16 $r; done
python3 - $AB <<'PY'
import re, sys, statistics as st, collections
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'T (\w) cpu(\d+) rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2))].append(float(m.group(3)))
for c, n in (('2', 'P'), ('16', 'E')):
    a, b = R.get(('a', c)), R.get(('b', c))
    if a and b: print(f'{n} {st.mean(a):,.0f} -> {st.mean(b):,.0f} {100*(st.mean(b)/st.mean(a)-1):+.2f}%  pairs ' + ' '.join(f'{100*(y/x-1):+.2f}' for x, y in zip(a, b)))
PY
