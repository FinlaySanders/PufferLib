#!/bin/bash
# full profile of an engine variant: -g PGO twin, host perf records (cycles+mispredicts, then frontend), callgrind per instruction
# usage: profile.sh <tag> <patch>...   (patches applied to the v2.4a kernel tree)
K=/puffertank/experiments/nethack-s1-kernel-20261016; N=/puffertank/experiments/nethack-engine-lines-20261014; X=/puffertank/experiments/nethack-scheduler-20261012
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot
PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training -g"
T=$1; shift; O=$K/gold/$T; mkdir -p $O; d=$N/engines/gold_$T; rm -rf $d; mkdir -p $d; cp -a $SRC $d/source
for p in "$@"; do python3 $p $d/source >> $O/src.log 2>&1 || { echo "PATCH FAILED $p" >> $O/LOG.txt; exit 1; }; done
(cd $N && python3 build_pgo.py gold_$T $FL > $O/pgo.out 2>&1) || { echo "BUILD FAILED" >> $O/LOG.txt; exit 1; }
echo "built $(grep 'PGO READY' $O/pgo.out | awk '{print $4}' | cut -c1-8) $(date -u +%T)" >> $O/LOG.txt
L=$d/build
# callgrind per instruction on an E-core while perf records run on the P-core
( env LD_LIBRARY_PATH=$L SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 30 \
    valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=$O/cg.out $A/replay_cgt 64 1 4096 512 $ACT > $O/cg_run.log 2>&1
  echo "callgrind done $(date -u +%T)" >> $O/LOG.txt ) &
for spec in "rec3:br_misp_retired.all_branches:upp,frontend_retired.dsb_miss:upp" "rec1:cycles:u,br_misp_retired.all_branches:u" "rec2:frontend_retired.dsb_miss:u,frontend_retired.l1i_miss:u,cycles:u"; do
  tag=${spec%%:*}; ev=${spec#*:}; cp -p $X/replay_sched6 $O/replay_g$tag
  if [ $(( $(date +%s) - $(cat $D/daemon_alive 2>/dev/null || echo 0) )) -lt 30 ]; then
    k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
    printf "PATTERN='replay_g%s 256'\nMODE='record'\nEVENTS='%s'\nDURATION='45'\nDELAY='40'\n" $tag "$ev" > $D/requests/${k}_g${T}_$tag.req.tmp && mv $D/requests/${k}_g${T}_$tag.req.tmp $D/requests/${k}_g${T}_$tag.req
    env LD_LIBRARY_PATH=$L SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $O/replay_g$tag 256 1 4096 16384 $ACT > $O/run_$tag.log 2>&1
    t=0; while [ ! -f $D/done/${k}_g${T}_$tag.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
    $PERF script -i $D/results/g${T}_$tag.data -F event,ip,sym,symoff,dso,period > $O/$tag.script.txt 2>/dev/null
    echo "$tag recorded $(grep -oE 'sps=[^ ]+' $O/run_$tag.log | tail -1) $(date -u +%T)" >> $O/LOG.txt
  else echo "$tag SKIPPED: perf server down" >> $O/LOG.txt; fi
done
wait
echo PROFILE_DONE >> $O/LOG.txt
