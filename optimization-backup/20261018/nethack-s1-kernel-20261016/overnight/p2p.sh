#!/bin/bash
# Phase 2p (sched_v74d): more forward overlap on top of NH_FWD_BRANCH (exact by construction):
#   NH_DEC_BRANCH=1  decoder q GEMM + rownorm and k GEMM on side streams, lin GEMM on the slot stream
#   NH_PRE_BRANCH=1  scheduler state/rng gather (sched_pre_kernel) on a side stream, overlapping the encoder; joined before the projection
#   NH_SAMPLER_PAR=1 sampler with the row staged in shared memory and the cumsum exps computed in parallel (same ops, same order)
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v74d
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"
echo "== phase 2p (decoder + pre-kernel overlap + parallel sampler; sched_v74d) start $(date -u +%T)" >> $OVT
fw() { grep -E "^SCHED_INFER" $R/ov_$1/run.log | tail -1 | grep -oE "forward_us=[0-9]+" | sed "s/^/      $1 /" >> $OVT; }
live() { run $1 "$BEST $S2 NH_FWD_BRANCH=1 $2" "" proof 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT; fw $1; }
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
X=""
live p_dplive "NH_DEC_BRANCH=1 NH_PRE_BRANCH=1 NH_SAMPLER_PAR=1"; gate p_dplive
if [ "$(cat $O/gate_p_dplive.txt)" = PASS ]; then X="NH_DEC_BRANCH=1 NH_PRE_BRANCH=1 NH_SAMPLER_PAR=1"
else
  live p_dlive "NH_DEC_BRANCH=1"; gate p_dlive; live p_plive "NH_PRE_BRANCH=1"; gate p_plive; live p_slive "NH_SAMPLER_PAR=1"; gate p_slive
  [ "$(cat $O/gate_p_dlive.txt)" = PASS ] && X="$X NH_DEC_BRANCH=1"; [ "$(cat $O/gate_p_plive.txt)" = PASS ] && X="$X NH_PRE_BRANCH=1"; [ "$(cat $O/gate_p_slive.txt)" = PASS ] && X="$X NH_SAMPLER_PAR=1"
fi
if [ -z "$X" ]; then echo "   2p gates FAILED; no timing" >> $OVT; echo P2P_DONE >> $OVT; exit 1; fi
. $O/night.env; echo "   2p bench night config: $NIGHT NH_FWD_BRANCH=1 | arm: $X" >> $OVT
for v in "p_br_a|" "p_x_a|$X" "p_br_b|" "p_x_b|$X" "p_br_c|" "p_x_c|$X" "p_s_a|NH_SAMPLER_PAR=1" "p_dp_a|NH_DEC_BRANCH=1 NH_PRE_BRANCH=1"; do
  bench "${v%%|*}" "$NIGHT NH_FWD_BRANCH=1 PUF_SCHED_TRACE=1 ${v#*|}"; fw "${v%%|*}"
done
echo P2P_DONE >> $OVT
