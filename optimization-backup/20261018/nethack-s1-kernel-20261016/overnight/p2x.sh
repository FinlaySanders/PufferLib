#!/bin/bash
# Phase 2x: long exactness certificate for the night config: live from-scratch h512 runs, 150 epochs (157M steps), base stack vs night
# config, per-epoch LIVE_PROOF hashes compared over all 150 epochs (episodes end and restart many times; covers every new path).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64_150.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
echo "== phase 2x (150-epoch live exactness certificate; sched_v78e) start $(date -u +%T)" >> $OVT
run x_base150 "$BEST PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0" "" proof 512
run x_night150 "$BEST $NIGHT" "" proof 512
python3 - >> $OVT <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
def ep(t): return [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read())]
a, b = h('x_base150'), h('x_night150')
print(f'   proof x_night150 vs x_base150: {sum(a[k] != b.get(k) for k in a)} diffs of {len(a)} epochs ({len(b)} in night run)')
for t in ('x_base150', 'x_night150'):
    e = ep(t); n = len(e)
    if n > 20: print(f'   {t}: epochs {n}, SPS epochs 10-49 {40*1.048576/sum(e[10:50]):.1f}K, 50-99 {50*1.048576/sum(e[50:100]):.1f}K, 100-end {(n-100)*1.048576/sum(e[100:]):.1f}K')
PY
echo P2X_DONE >> $OVT
