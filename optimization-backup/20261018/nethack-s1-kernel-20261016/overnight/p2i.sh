#!/bin/bash
# Phase 2i: learner SM count around the sweet spot (96 = +1.8% in 2h; 64 training-bound).
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v71g
S2="PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0 PUF_SCHED_TRACE=1"
T() { echo "PUF_GREEN_SM=$((128 - $1)) PUF_GREEN_INFER=0 PUF_GREEN_TRAIN=1"; }
echo "== phase 2i (learner SMs 80-112; sched_v71g) start $(date -u +%T)" >> $OVT
fwd() { grep -E "SCHED_INFER" $R/ov_$1/run.log | tail -3 | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="forwards")f+=a[2]; if(a[1]=="forward_us")u+=a[2]}; n++} END{printf "      %s forwards/epoch %.0f forward_us %.0f\n", t, f/n, u/n}' >> $OVT; }
for v in "i_base_a|" "i_t96a|$(T 96)" "i_t112|$(T 112)" "i_t80|$(T 80)" "i_base_b|" "i_t96b|$(T 96)" "i_t104|$(T 104)" "i_t88|$(T 88)" "i_base_c|" "i_t96c|$(T 96)"; do
  bench "${v%%|*}" "$S2 ${v#*|}"; fwd "${v%%|*}"
done
echo P2I_DONE >> $OVT
