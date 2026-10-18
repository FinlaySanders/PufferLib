#!/bin/bash
# Inventory prefetch hint (pk_invpf = pk_inv + hint array + prefetch, NLE_INV_PF 1 = step start, 2 = fill start, 0 = off; true-glyph pass fused).
# Prediction: box rt450 +2-4%, trainer +1-2% vs pk_inv.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; RES=$O/INVPF.txt; X=/puffertank/experiments/nethack-scheduler-20261012
L0=/puffertank/experiments/nethack-s1-kernel-20261016/engines/pk_inv/build; L1=/puffertank/experiments/nethack-s1-kernel-20261016/engines/pk_invpf/build
CHAMP=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions; COMP=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "== inventory prefetch start $(date -u +%T)" >> $RES
gate() { env LD_LIBRARY_PATH=$2 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=8192 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $X/replay_sched6 128 1 $4 8192 $3 > $O/invpf_gate_$1.log 2>&1
  h=$(grep -oE 'obs=[0-9a-f]+' $O/invpf_gate_$1.log | head -1); s=$(grep -oE ' sps=[0-9.]+' $O/invpf_gate_$1.log | head -1)
  echo "   gate $1 $h$s (want obs=$5) $([ "$h" = "obs=$5" ] && echo SAME || echo DIFFERS)" >> $RES; [ "$h" = "obs=$5" ]; }
ok=1
gate comp_pf $L1 $COMP 4096 eb8b0ad16460389b || ok=0; gate champ_pf $L1 $CHAMP 20480 2b81b3ae77721749 || ok=0
NLE_INV_PF=2 gate champ_pf2 $L1 $CHAMP 20480 2b81b3ae77721749 || ok=0
. $O/ovlib.sh; B=$X/trainer/binaries/sched_v79s; . $O/night.env
run invpf_live "$BEST PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 LD_LIBRARY_PATH=$L1" "" proof 512
python3 - >> $RES <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
a, b = h('k_base_1'), h('invpf_live'); d = sum(a[k] != b.get(k) for k in a)
print(f'   live proof invpf_live vs k_base_1: {d} diffs of {len(a)} epochs ({len(b)} in run)')
open('/puffertank/experiments/nethack-s1-kernel-20261016/overnight/invpf_gate.txt', 'w').write('PASS' if d == 0 and len(b) == len(a) and len(a) > 10 else 'FAIL')
PY
[ "$(cat $O/invpf_gate.txt)" = PASS ] || ok=0
if [ $ok != 1 ]; then echo "   GATES FAILED: no timing" >> $RES; echo INVPF_DONE >> $RES; exit 1; fi
box() { env LD_LIBRARY_PATH=$2 NLE_INV_PF=$3 SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=450 SCHED_FWD_US=450 $X/replay_sched6 2048 24 10240 16384 $CHAMP > $O/invpf_box_$1.log 2>&1
  echo "   box $1 $(grep -oE ' sps=[0-9.]+|busy_sps=[0-9.]+' $O/invpf_box_$1.log | tr '\n' ' ')" >> $RES; }
box inv_a $L0 0; box pf1_a $L1 1; box pf2_a $L1 2; box inv_b $L0 0; box pf1_b $L1 1; box pf2_b $L1 2; box inv_c $L0 0; box pf1_c $L1 1; box pf0_a $L1 0
F="$NIGHT PUF_SCHED_HOT_CAP=16 PUF_SCHED_TRACE=1"
for v in "p_inv_a|LD_LIBRARY_PATH=$L0" "p_pf1_a|LD_LIBRARY_PATH=$L1" "p_inv_b|LD_LIBRARY_PATH=$L0" "p_pf1_b|LD_LIBRARY_PATH=$L1" "p_pf1_c|LD_LIBRARY_PATH=$L1" "p_inv_c|LD_LIBRARY_PATH=$L0"; do
  OVT=$RES bench "ipf_${v%%|*}" "$F ${v#*|}"
done
echo INVPF_DONE >> $RES
