#!/bin/bash
# Fix 1 (engine pk_inv = pk_lg + inventory vector skipped when inv_strs is unbound): gates, then box-harness and trainer A/B vs pk_lg.
# Prediction: trainer +4-5% at the target config; box rt450 larger; warm single core small.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; RES=$O/INV.txt; X=/puffertank/experiments/nethack-scheduler-20261012
L0=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build; L1=/puffertank/experiments/nethack-s1-kernel-20261016/engines/pk_inv/build
CHAMP=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions; COMP=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "== fix 1 (inventory vector) start $(date -u +%T)" >> $RES
gate() { # tag lib corpus warm want
  env LD_LIBRARY_PATH=$2 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=8192 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $X/replay_sched6 128 1 $4 8192 $3 > $O/inv_gate_$1.log 2>&1
  h=$(grep -oE 'obs=[0-9a-f]+' $O/inv_gate_$1.log | head -1); s=$(grep -oE ' sps=[0-9.]+' $O/inv_gate_$1.log | head -1)
  echo "   gate $1 $h$s (want obs=$5) $([ "$h" = "obs=$5" ] && echo SAME || echo DIFFERS)" >> $RES; [ "$h" = "obs=$5" ]; }
ok=1
gate comp_lg $L0 $COMP 4096 eb8b0ad16460389b || ok=0; gate comp_inv $L1 $COMP 4096 eb8b0ad16460389b || ok=0
gate champ_lg $L0 $CHAMP 20480 2b81b3ae77721749 || ok=0; gate champ_inv $L1 $CHAMP 20480 2b81b3ae77721749 || ok=0
. $O/ovlib.sh; B=$X/trainer/binaries/sched_v79s; . $O/night.env
run inv_live "$BEST PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 LD_LIBRARY_PATH=$L1" "" proof 512
python3 - >> $RES <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
a, b = h('k_base_1'), h('inv_live'); d = sum(a[k] != b.get(k) for k in a)
print(f'   live proof inv_live vs k_base_1: {d} diffs of {len(a)} epochs ({len(b)} in run)')
open('/puffertank/experiments/nethack-s1-kernel-20261016/overnight/inv_gate.txt', 'w').write('PASS' if d == 0 and len(b) == len(a) and len(a) > 10 else 'FAIL')
PY
[ "$(cat $O/inv_gate.txt)" = PASS ] || ok=0
if [ $ok != 1 ]; then echo "   GATES FAILED: no timing" >> $RES; echo INV_DONE >> $RES; exit 1; fi
box() { # tag lib rt
  env LD_LIBRARY_PATH=$2 SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=$3 SCHED_FWD_US=$3 $X/replay_sched6 2048 24 10240 16384 $CHAMP > $O/inv_box_$1.log 2>&1
  echo "   box $1 rt=$3 $(grep -oE ' sps=[0-9.]+|busy_sps=[0-9.]+' $O/inv_box_$1.log | tr '\n' ' ')" >> $RES; }
box lg450a $L0 450; box inv450a $L1 450; box lg450b $L0 450; box inv450b $L1 450; box inv450c $L1 450; box lg450c $L0 450; box lg0 $L0 0; box inv0 $L1 0
F="$NIGHT PUF_SCHED_HOT_CAP=16 PUF_SCHED_TRACE=1"
for v in "t_lg_a|" "t_inv_a|LD_LIBRARY_PATH=$L1" "t_lg_b|" "t_inv_b|LD_LIBRARY_PATH=$L1" "t_inv_c|LD_LIBRARY_PATH=$L1" "t_lg_c|"; do
  OVT=$RES bench "inv_${v%%|*}" "$F ${v#*|}"
  grep -E "SCHED_STEPCOST" $R/ov_inv_${v%%|*}/run.log | tail -1 | cut -c1-150 | sed 's/^/      /' >> $RES
done
echo INV_DONE >> $RES
