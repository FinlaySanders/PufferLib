#!/bin/bash
# Phase 2k: learner-only green context on LIVE from-scratch runs (young, training-heavy regime) + exactness (per-epoch LIVE_PROOF hashes).
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v72d
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"
K=${K96:-96}; G="PUF_GREEN_SM=$((128 - K)) PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1"
echo "== phase 2k (live young regime + exactness, learner on $K SMs; sched_v72d) start $(date -u +%T)" >> $OVT
live() { run $1 "$BEST $S2 $2" "" proof 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT; }
live k_base_1 ""; live k_green_1 "$G"; live k_base_2 ""; live k_green_2 "$G"
python3 - >> $OVT <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/ov_{t}/run.log', errors='replace').read()))
a = h('k_base_1')
for t in ('k_base_2', 'k_green_1', 'k_green_2'):
    b = h(t); print(f'   proof {t} vs k_base_1: {sum(a[k] != b.get(k) for k in a)} diffs of {len(a)} epochs')
PY
echo P2K_DONE >> $OVT
