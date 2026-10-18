#!/bin/bash
# Phase 2m (sched_v73b), two exact forward-latency changes:
#   NH_FWD_BRANCH=1   inference encoder branches forked onto 4 side streams of the slot stream (same kernels)
#   NH_FRONT_THREADS  nh_front_kernel block size 256 -> 1024 (one block per row, per-element stages + integer atomics only)
# Gates: per-epoch LIVE_PROOF hashes vs k_base_1 (v72d, same config without the flags). Then mature bench A/B on the night config.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v73b
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"
echo "== phase 2m (encoder branches + front block size; sched_v73b) start $(date -u +%T)" >> $OVT
live() { run $1 "$BEST $S2 $2" "" proof 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT
  fw $1; }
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
live m_brlive "NH_FWD_BRANCH=1"; grep -m1 "NH_FWD_BRANCH" $R/ov_m_brlive/run.log | sed 's/^/      /' >> $OVT; gate m_brlive
live m_ftlive "NH_FRONT_THREADS=1024"; gate m_ftlive
BR=""; FT=""
[ "$(cat $O/gate_m_brlive.txt)" = PASS ] && BR="NH_FWD_BRANCH=1"
[ "$(cat $O/gate_m_ftlive.txt)" = PASS ] && FT="NH_FRONT_THREADS=1024"
if [ -z "$BR$FT" ]; then echo "   both gates FAILED; no timing" >> $OVT; echo P2M_DONE >> $OVT; exit 1; fi
. $O/night.env; echo "   2m bench night config: $NIGHT | arms: br='$BR' ft='$FT'" >> $OVT
A="m_base_a|"; [ -n "$BR" ] && A="$A m_br_a|$BR"; [ -n "$FT" ] && A="$A m_ft_a|$FT"; [ -n "$BR" ] && [ -n "$FT" ] && A="$A m_both_a|$BR,$FT"
A="$A m_base_b|"; [ -n "$BR" ] && A="$A m_br_b|$BR"; [ -n "$FT" ] && A="$A m_ft_b|$FT"; [ -n "$BR" ] && [ -n "$FT" ] && A="$A m_both_b|$BR,$FT"
A="$A m_base_c|"; [ -n "$BR" ] && [ -n "$FT" ] && A="$A m_both_c|$BR,$FT"
for v in $A; do
  bench "${v%%|*}" "$NIGHT PUF_SCHED_TRACE=1 $(echo ${v#*|} | tr ',' ' ')"; fw "${v%%|*}"
done
if [ -n "$BR" ] && [ -n "$FT" ]; then live m_bothlive "$BR $FT"; gate m_bothlive; fi
echo P2M_DONE >> $OVT
