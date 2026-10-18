#!/bin/bash
# compiler lever: the pk_c7 source (all kept patches) built with clang-18 IR PGO + ThinLTO; gates, timing vs gcc pk_c7, then the live gate
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014
C=/puffertank/experiments/nethack-compact-state-20261008; X=/puffertank/experiments/nethack-scheduler-20261012
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
v=${1:-c7cl}; SRCENG=${SRCENG:-pk_c7}; LOG=$W/LOG.txt; AB=$W/AB_$v.txt; BASE=${BASELIB:-$N/engines/$SRCENG/build}
CFL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection -Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-function-pointer-types -Wno-error=implicit-int ${EXTRA_FL:-}"
BOXENV="SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0"
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
run() { env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$6 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $3 $X/replay_sched6 128 1 $4 $5 $ACT > $W/r_$2_c$3_w$4_$7.log 2>&1
  echo "AB $2 cpu$3 warm$4 rep$7 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/r_$2_c$3_w$4_$7.log | tr '\n' ' ')" >> $AB; }
[ -n "$WAIT_FOR" ] && { while ! grep -qs PROFILE_DONE $WAIT_FOR; do sleep 10; done; }
d=$N/engines/pk_$v; log "clang round $v start (source $SRCENG, flags $CFL)"
rm -rf $d; mkdir -p $d; cp -a $N/engines/$SRCENG/source $d/source; ln -sfn $d $C/engines/lines_pk_$v
(cd $N && python3 build_pgo_clang.py pk_$v $CFL > $W/pgo_$v.out 2>&1) || { log "CLANG PGO BUILD FAILED (tail in $W/pgo_$v.out)"; exit 1; }
log "CLANG PGO $(grep 'PGO READY' $W/pgo_$v.out | awk '{print $4}' | cut -c1-8)"
(cd $C && python3 check.py --quick lines_pk_$v > $W/gates_$v.log 2>&1); g=$?; p=$(grep -c '^PASS' $W/gates_$v.log)
(cd $C && python3 check.py --hash-only lines_pk_$v > $W/corpus_$v.log 2>&1); c=$(grep HASHES $W/corpus_$v.log)
h=$(env LD_LIBRARY_PATH=$d/build SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
log "EXACT: gates rc=$g passes=$p corpus [$c] 8-game $h"
[ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" && [ "$h" = "obs=948bc4a0d1ab2b7b" ] || { log "NOT EXACT"; echo "CLANG_DONE $v" >> $LOG; exit 1; }
for r in 1 2 3; do run $BASE base 2 4096 16384 16384 $r; run $d/build $v 2 4096 16384 16384 $r; done
for r in 1 2; do run $BASE base 16 4096 16384 16384 $r; run $d/build $v 16 4096 16384 16384 $r; done
for r in 1 2 3; do for e in base $v; do L=$BASE; [ $e = $v ] && L=$d/build
  env LD_LIBRARY_PATH=$L $BOXENV $A/replay_pkA 2048 24 8192 8192 $ACT > $W/box_${e}_$r.log 2>&1
  echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/box_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done
python3 - $AB $v >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list); v = sys.argv[2]
for l in open(sys.argv[1]):
    m = re.match(r'(AB|BOX) (\S+)(?: cpu(\d+) warm(\d+))? rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2), m.group(3), m.group(4))].append(float(m.group(5)))
out = []
for kind, c, w, name in (('AB', '2', '4096', 'P mature'), ('AB', '16', '4096', 'E mature'), ('BOX', None, None, 'box')):
    b, e = R.get((kind, 'base', c, w)), R.get((kind, v, c, w))
    if b and e: out.append(f'{name} {st.mean(b):,.0f} -> {st.mean(e):,.0f} {100*(st.mean(e)/st.mean(b)-1):+.2f}%')
print('SUMMARY ' + v + ' (clang vs gcc): ' + ', '.join(out))
PY
echo "CLANG_DONE $v" >> $LOG
