#!/bin/bash
# Phase 6: live exactness certificate of the complete final config (night + hot cap 16), 37 epochs vs k_base_1.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 6 (final config live certificate; sched_v78e) start $(date -u +%T)" >> $OVT
run c_final "$BEST $NIGHT PUF_SCHED_HOT_CAP=16" "" proof 512
python3 - >> $OVT <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
a, b = h('k_base_1'), h('c_final')
print(f'   proof c_final vs k_base_1: {sum(a[k] != b.get(k) for k in a)} diffs of {len(a)} epochs ({len(b)} in run)')
PY
echo P6_DONE >> $OVT
