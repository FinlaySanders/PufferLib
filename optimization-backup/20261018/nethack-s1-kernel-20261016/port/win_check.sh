#!/bin/bash
# single-core best2 vs best5 on the box's step window (warm 8192, 2048 steps): scheduler harness (old packer) and box harness
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; LOG=$W/LOG.txt; O=$W/WINCHECK.txt
until grep -q KSHAPE_DONE $LOG; do sleep 10; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
H6=/puffertank/experiments/nethack-scheduler-20261012/replay_sched6; HA=/puffertank/experiments/nethack-headroom-20261015/replay_pkA
for r in 1 2 3; do for h in sched6 pkA; do H=$H6; [ $h = pkA ] && H=$HA; for e in best2 best5; do
  env LD_LIBRARY_PATH=$N/pk_$e/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=2048 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $H 128 1 8192 2048 $ACT > $W/win_${h}_${e}_$r.log 2>&1
  echo "WIN $h $e cpu2 rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/win_${h}_${e}_$r.log | tr '\n' ' ')" >> $O; done; done; done
python3 - $O >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'WIN (\S+) (\S+) cpu2 rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2))].append(float(m.group(3)))
print('WINCHECK (P-core, box step window 8192-10240, 3 reps): ' + ', '.join(f'{h} best2 {st.mean(R[(h,"best2")]):,.0f} -> best5 {st.mean(R[(h,"best5")]):,.0f} {100*(st.mean(R[(h,"best5")])/st.mean(R[(h,"best2")])-1):+.2f}%' for h in ('sched6', 'pkA')))
PY
echo WINCHECK_DONE >> $LOG
