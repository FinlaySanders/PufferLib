#!/bin/bash
# Q3 test: grouped Muon (PUF_MUON_GROUPED=1, tuned for many small matrices) vs per-matrix cuBLAS Muon, at 15M (shipped config) and 1.1M (our target).
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus; CK=/puffertank/docker/champion10_20261011/fixed/s3004/checkpoints/nethack/champ10f_s3004/0000000999817216.bin
until grep -q TRACE15B_DON[E] $RES; do sleep 5; done
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
echo "== Muon A/B start $(date -u +%T)" >> $RES
sp() { grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+ mean_turn=[0-9.]+" $2 | awk -v t=$1 -v N=$3 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[++c]=a[2]}} END{if(c<6){print "   " t " FAILED epochs=" c; exit} x=0;k=0; for(i=int(c/2)+1;i<c;i++){x+=s[i];k++} printf "   %-16s epoch2h %.1f ms -> %.1fK SPS | last (train-only) epoch %.0f ms\n", t, 1000*x/k, N/(x/k)/1000, 1000*s[c]}' >> $RES; }
SV=$SRC
m15() { local nm=$1; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64_15m.sh
  run mu15_$nm "PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 PUF_PERF_START_WEIGHTS=$CK PUF_PERF_FREEZE=1 $BEST $NIGHT PUF_SCHED_HOT_CAP=16 $2" "" "" 512 512; SRC=$SV
  sp m15_$nm $R/ov_mu15_$nm/run.log 262144; }
m11() { local nm=$1; run mu11_$nm "$RP $BEST $NIGHT PUF_SCHED_HOT_CAP=16 $2" "" "" 512; sp m11_$nm $R/ov_mu11_$nm/run.log 1048576; }
m15 grouped_a ""; m15 cublas_a "PUF_MUON_GROUPED=0 PUF_MUON_LANES=4"; m15 cublas_b "PUF_MUON_GROUPED=0 PUF_MUON_LANES=4"; m15 grouped_b ""
m11 grouped_a ""; m11 cublas_a "PUF_MUON_GROUPED=0 PUF_MUON_LANES=4"; m11 grouped_b ""; m11 cublas_b "PUF_MUON_GROUPED=0 PUF_MUON_LANES=4"
echo MUON_AB_DONE >> $RES
