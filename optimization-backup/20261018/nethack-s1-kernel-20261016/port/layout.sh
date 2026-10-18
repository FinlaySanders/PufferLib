#!/bin/bash
# layout sensitivity: k4cfl, mb2, mb3 each built at -falign-functions default/32/64 (same source, same PGO profile workload);
# 8-game hash per build, then P-core timing interleaved over all nine builds, 2 rounds
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$W/LAYOUT.txt
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training"
echo "layout start $(date -u +%T)" >> $L
for v in k4cfl k4cflmb2 k4cflmb3; do for a in 32 64; do
  d=$N/engines/lay_${v}_a$a; rm -rf $d; mkdir -p $d; cp -a $N/engines/pk_$v/source $d/source
  (cd $N && python3 build_pgo.py lay_${v}_a$a $FL -falign-functions=$a > $W/lay_${v}_a$a.pgo.out 2>&1) || { echo "BUILD FAILED $v $a" >> $L; exit 1; }
  h=$(env LD_LIBRARY_PATH=$d/build SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
  echo "built lay_${v}_a$a $(grep 'PGO READY' $W/lay_${v}_a$a.pgo.out | awk '{print $4}' | cut -c1-8) 8-game $h" >> $L
done; done
libs="k4cfl:$N/engines/pk_k4cfl/build k4cfl_a32:$N/engines/lay_k4cfl_a32/build k4cfl_a64:$N/engines/lay_k4cfl_a64/build"
libs="$libs mb2:$N/engines/pk_k4cflmb2/build mb2_a32:$N/engines/lay_k4cflmb2_a32/build mb2_a64:$N/engines/lay_k4cflmb2_a64/build"
libs="$libs mb3:$N/engines/pk_k4cflmb3/build mb3_a32:$N/engines/lay_k4cflmb3_a32/build mb3_a64:$N/engines/lay_k4cflmb3_a64/build"
for r in 1 2; do for x in $libs; do t=${x%%:*}; lib=${x#*:}
  env LD_LIBRARY_PATH=$lib SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 128 1 4096 16384 $ACT > $W/lay_t_${t}_$r.log 2>&1
  echo "LAY $t rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/lay_t_${t}_$r.log | tr '\n' ' ')" >> $L; done; done
python3 - $L <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'LAY (\S+) rep\d+\s+sps=([\d.]+)', l)
    if m: R[m.group(1)].append(float(m.group(2)))
base = {a: st.mean(R[f'k4cfl{a}']) for a in ('', '_a32', '_a64') if R.get(f'k4cfl{a}')}
for v in ('k4cfl', 'mb2', 'mb3'):
    print(v, '  '.join(f"{a or '_a16'}: {st.mean(R[v + a]):,.0f} ({100 * (st.mean(R[v + a]) / base[a] - 1):+.2f}% vs k4cfl{a or ''})" for a in ('', '_a32', '_a64') if R.get(v + a)))
PY
echo LAYOUT_DONE >> $L
