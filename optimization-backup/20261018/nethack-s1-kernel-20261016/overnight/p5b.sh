#!/bin/bash
# Phase 5b: final paired bench of the updated config (night.env NIGHT + NIGHT2 extras from 2z) vs night config vs start of night, interleaved.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
X2=$(cat $O/night2_extra.txt)
echo "== phase 5b (final paired bench; sched_v78e; night: $NIGHT | extra: $X2) start $(date -u +%T)" >> $OVT
fin() { run $1 "$RP $2 PUF_SCHED_TRACE=1" "" "" 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT
  grep -E "SCHED_INFER" $R/ov_$1/run.log | tail -1 | cut -c1-120 | sed 's/^/      /' >> $OVT; }
fin g_sot_1 "$BEST"; fin g_new_1 "$BEST $NIGHT $X2"; fin g_night_1 "$BEST $NIGHT"
fin g_sot_2 "$BEST"; fin g_new_2 "$BEST $NIGHT $X2"; fin g_night_2 "$BEST $NIGHT"
fin g_sot_3 "$BEST"; fin g_new_3 "$BEST $NIGHT $X2"; fin g_new_4 "$BEST $NIGHT $X2"
echo P5B_DONE >> $OVT
