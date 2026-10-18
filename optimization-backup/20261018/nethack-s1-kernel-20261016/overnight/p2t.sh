#!/bin/bash
# Phase 2t (sched_v77z): slot inputs without the copy engine (exact: same bytes):
#   PUF_SCHED_ZC_SMALL=1  rewards/terminals/row ids/steps read from pinned host memory by one kernel (was 4 small H2D copies)
#   PUF_SCHED_ZC_POP=1    rows not yet streamed at the pop read from pinned staging by a kernel (was an H2D on the prefetch stream)
#   PUF_SCHED_ZC_ACT=1    valid action rows written into the pinned host buffer by a kernel (was an 80 KB D2H of all R rows)
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v77z
. $O/night.env
echo "== phase 2t (zero-copy slot inputs; sched_v77z; night: $NIGHT) start $(date -u +%T)" >> $OVT
fw() { grep -E "^SCHED_INFER|^SCHED_PREFETCH" $R/ov_$1/run.log | tail -2 | grep -oE "forward_us=[0-9]+|streamed_frac=[0-9.]+" | tr '\n' ' ' | sed "s/^/      $1 /" >> $OVT; echo >> $OVT; }
gate() { python3 - $1 >> $OVT <<'PY'
import re, sys
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
a, b = h('k_base_1'), h(sys.argv[1])
d = sum(a[k] != b.get(k) for k in a); ok = d == 0 and len(a) > 10 and len(b) == len(a)
print(f'   proof {sys.argv[1]} vs k_base_1: {d} diffs of {len(a)} epochs ({len(b)} in run) -> {"PASS" if ok else "FAIL"}')
open(f'/puffertank/experiments/nethack-s1-kernel-20261016/overnight/gate_{sys.argv[1]}.txt', 'w').write('PASS' if ok else 'FAIL')
PY
}
ZC="PUF_SCHED_ZC_SMALL=1 PUF_SCHED_ZC_POP=1 PUF_SCHED_ZC_ACT=1"
run t_live "$BEST $NIGHT $ZC" "" proof 512; fw t_live; gate t_live
if [ "$(cat $O/gate_t_live.txt)" != PASS ]; then echo "   2t gate FAILED; no timing" >> $OVT; echo P2T_DONE >> $OVT; exit 1; fi
for v in "t_base_a|" "t_zc_a|$ZC" "t_base_b|" "t_zc_b|$ZC" "t_small_a|PUF_SCHED_ZC_SMALL=1" "t_act_a|PUF_SCHED_ZC_ACT=1" "t_base_c|" "t_zc_c|$ZC"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; fw "${v%%|*}"
done
echo P2T_DONE >> $OVT
