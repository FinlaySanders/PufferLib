#!/bin/bash
# Phase 2s (sched_v76s): NH_FRONT_SPREAD=1 (front-kernel stage loops start at different threads + message pool with 8 gathers in flight;
# same per-element code and same sum order -> exact), at 1024 and 256 threads. Stage profile, live gate, then A/B on the night config.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v76s
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"
. $O/night.env
echo "== phase 2s (front spread; sched_v76s; night: $NIGHT) start $(date -u +%T)" >> $OVT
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
bench s_prof "$NIGHT NH_FRONT_SPREAD=1 NH_FRONT_PROF=1"
grep "^NH_FRONT_PROF" $R/ov_s_prof/run.log | tail -2 | sed 's/^/      /' >> $OVT
run s_live "$BEST $NIGHT NH_FRONT_SPREAD=1 NH_FRONT_THREADS=1024" "" proof 512; fw s_live
run s_live256 "$BEST $NIGHT NH_FRONT_SPREAD=1" "" proof 512; fw s_live256
gate s_live; gate s_live256
A="s_base_a|"
[ "$(cat $O/gate_s_live.txt)" = PASS ] && A="$A s_sp1024a|NH_FRONT_SPREAD=1,NH_FRONT_THREADS=1024"
[ "$(cat $O/gate_s_live256.txt)" = PASS ] && A="$A s_sp256a|NH_FRONT_SPREAD=1"
A="$A s_base_b|"
[ "$(cat $O/gate_s_live.txt)" = PASS ] && A="$A s_sp1024b|NH_FRONT_SPREAD=1,NH_FRONT_THREADS=1024"
[ "$(cat $O/gate_s_live256.txt)" = PASS ] && A="$A s_sp256b|NH_FRONT_SPREAD=1"
A="$A s_base_c|"
for v in $A; do bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 $(echo ${v#*|} | tr ',' ' ')"; fw "${v%%|*}"; done
echo P2S_DONE >> $OVT
