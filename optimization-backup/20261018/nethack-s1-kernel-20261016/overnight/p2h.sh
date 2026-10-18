#!/bin/bash
# Phase 2h: confine only the learner (green context of K SMs), inference keeps all 128 SMs. Mature regime: training has slack;
# spreading it thinner should cut its memory pressure on inference -> shorter forward -> shorter round trip -> warmer steps.
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v71g
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 PUF_SCHED_TRACE=1"
T() { echo "PUF_GREEN_SM=$((128 - $1)) PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1"; }
echo "== phase 2h (learner-only green context; sched_v71g) start $(date -u +%T)" >> $OVT
fwd() { grep -E "SCHED_INFER" $R/ov_$1/run.log | tail -3 | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="forwards")f+=a[2]; if(a[1]=="forward_us")u+=a[2]}; n++} END{printf "      %s forwards/epoch %.0f forward_us %.0f\n", t, f/n, u/n}' >> $OVT; }
for v in "h_base_a|" "h_t96|$(T 96)" "h_t64|$(T 64)" "h_base_b|" "h_t48|$(T 48)" "h_t32|$(T 32)" "h_base_c|" "h_t64b|$(T 64)" "h_t48b|$(T 48)"; do
  bench "${v%%|*}" "$S2 ${v#*|}"; fwd "${v%%|*}"
done
echo P2H_DONE >> $OVT
