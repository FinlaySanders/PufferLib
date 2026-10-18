#!/bin/bash
# Phase 2u (sched_v78e): PUF_SCHED_EARLY_ACT=1 = the actions' D2H + an external event inside the slot graph right after the sampler; the slot
# thread returns actions while the post kernel (state/rng/record scatter, ~7.5 us) still runs; slot streams synced at segment end. Exact.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2u (early action return; sched_v78e; night: $NIGHT) start $(date -u +%T)" >> $OVT
fw() { grep -E "^SCHED_INFER" $R/ov_$1/run.log | tail -1 | grep -oE "forward_us=[0-9]+" | sed "s/^/      $1 /" >> $OVT; }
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
run u_live "$BEST $NIGHT PUF_SCHED_EARLY_ACT=1" "" proof 512; fw u_live; gate u_live
if [ "$(cat $O/gate_u_live.txt)" != PASS ]; then echo "   2u gate FAILED; no timing" >> $OVT; echo P2U_DONE >> $OVT; exit 1; fi
for v in "u_base_a|" "u_ea_a|PUF_SCHED_EARLY_ACT=1" "u_base_b|" "u_ea_b|PUF_SCHED_EARLY_ACT=1" "u_base_c|" "u_ea_c|PUF_SCHED_EARLY_ACT=1"; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 ${v#*|}"; fw "${v%%|*}"
done
echo P2U_DONE >> $OVT
