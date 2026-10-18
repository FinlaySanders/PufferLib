#!/bin/bash
# packer A/B on the box harness source (replay_s2.c): base audit vs a variant, same engine; P x3, E x2, box x4 interleaved
E=/puffertank/experiments/nethack-s2-sweep-20261016; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
V=$1; ENG=${2:-/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best4/build}; AB=$E/AB_$V.txt
until grep -q BOX4D_DONE $LOG; do sleep 10; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
echo "[$(date -u +%T)] packer A/B $V start (engine $ENG)" >> $LOG
run() { env LD_LIBRARY_PATH=$ENG SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $2 $E/replay_$1 128 1 4096 16384 $ACT > $E/r_$1_c$2_$3.log 2>&1
  echo "AB $1 cpu$2 rep$3 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $E/r_$1_c$2_$3.log | tr '\n' ' ')" >> $AB; }
for r in 1 2 3; do run audit 2 $r; run $V 2 $r; done
for r in 1 2; do run audit 16 $r; run $V 16 $r; done
for r in 1 2 3 4; do for v in audit $V; do
  env LD_LIBRARY_PATH=$ENG SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 $E/replay_$v 2048 24 8192 2048 $ACT > $E/box_${v}_$r.log 2>&1
  echo "BOX $v rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $E/box_${v}_$r.log | tr '\n' ' ')" >> $AB; done; done
python3 - $AB $V >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list); v = sys.argv[2]
for l in open(sys.argv[1]):
    m = re.match(r'(AB|BOX) (\S+)(?: cpu(\d+))? rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2), m.group(3))].append(float(m.group(4)))
out = []
for kind, c, name in (('AB', '2', 'P mature'), ('AB', '16', 'E mature'), ('BOX', None, 'box x4')):
    b, e = R.get((kind, 'audit', c)), R.get((kind, v, c))
    if b and e: out.append(f'{name} {st.mean(b):,.0f} -> {st.mean(e):,.0f} {100*(st.mean(e)/st.mean(b)-1):+.2f}%')
print('SUMMARY packer ' + v + ': ' + ', '.join(out))
PY
echo "PACKER_AB_DONE $V" >> $LOG
