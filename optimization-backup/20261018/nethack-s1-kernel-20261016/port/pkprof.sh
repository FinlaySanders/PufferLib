#!/bin/bash
# host perf profile of the box harness (replay_pkA, packer headers_p) on one P-core: cycles + mispredicts per symbol
# usage: pkprof.sh <tag> <engine build dir>
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; A=/puffertank/experiments/nethack-headroom-20261015
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
T=$1; L=$2; O=$W/pkprof_$T; mkdir -p $O; cp -p $A/replay_pkA $O/replay_pkp$T
[ $(( $(date +%s) - $(cat $D/daemon_alive 2>/dev/null || echo 0) )) -lt 30 ] || { echo "[$(date -u +%T)] pkprof $T SKIPPED: perf server down" >> $W/LOG.txt; exit 1; }
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
printf "PATTERN='replay_pkp%s 128'\nMODE='record'\nEVENTS='cycles:u,br_misp_retired.all_branches:u'\nDURATION='30'\nDELAY='20'\n" $T > $D/requests/${k}_pkp$T.req.tmp && mv $D/requests/${k}_pkp$T.req.tmp $D/requests/${k}_pkp$T.req
env LD_LIBRARY_PATH=$L SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $O/replay_pkp$T 128 1 4096 16384 $ACT > $O/run.log 2>&1
t=0; while [ ! -f $D/done/${k}_pkp$T.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
$PERF script -i $D/results/pkp$T.data -F event,ip,sym,symoff,dso,period > $O/script.txt 2>/dev/null
python3 $W/pkshare.py $O/script.txt > $O/share.txt
{ echo "[$(date -u +%T)] pkprof $T (box harness, $(grep -oE ' sps=[0-9.]+' $O/run.log | tail -1)):"; head -25 $O/share.txt | sed 's/^/  /'; } >> $W/LOG.txt
