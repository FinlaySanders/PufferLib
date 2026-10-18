#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
run() { tag=tr_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v24tr train --headless $2#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=4 PUF_SCHED_TRACE=1#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $3#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null
  echo "== $1 ($2 $3)" >> $T/TRACE.txt; tr '\r' '\n' < $R/$tag/run.log | grep '^SCHED_GAME' | tail -3 >> $T/TRACE.txt; }
run sync_w600 "--base.async=0" "PUF_SCHED_WINDOW_US=600"
run async_w600 "" "PUF_SCHED_WINDOW_US=600"
run sync_mock_w300 "--base.async=0" "PUF_SCHED_WINDOW_US=300 PUF_SCHED_MOCK_FORWARD=1"
echo TRACE_DONE >> $T/TRACE.txt
