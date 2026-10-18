#!/bin/bash
# Phase 5: final paired bench, interleaved: exact base | start-of-night stack | night's best (2 slots + lag 2.0 + learner on 96 SMs).
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v77z
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
echo "== phase 5 (final paired bench; sched_v77z; night: $NIGHT) start $(date -u +%T)" >> $OVT
fin() { run $1 "$RP $2 PUF_SCHED_TRACE=1" "" "" 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT
  grep -E "SCHED_STEPCOST|SCHED_INFER" $R/ov_$1/run.log | tail -2 | cut -c1-200 | sed 's/^/      /' >> $OVT; }
fin f_sot_1 "$BEST"; fin f_best_1 "$BEST $NIGHT"; fin f_exact_1 ""
fin f_sot_2 "$BEST"; fin f_best_2 "$BEST $NIGHT"; fin f_sot_3 "$BEST"; fin f_best_3 "$BEST $NIGHT"; fin f_exact_2 ""
echo P5_DONE >> $OVT
