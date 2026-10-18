#!/bin/bash
# after LEVERS2: hot-set cap sweep (cover the ~600 us inference round trip) at 1.1M async 2048 agents, window 300
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
until grep -q LEVERS2_DONE $T/LEVERS2.txt 2>/dev/null; do sleep 10; done
run() { tag=lever3_$1; S=$T/run_$tag.sh
  sed -e "s#PUF_SCHED_HOT_CAP=12#PUF_SCHED_HOT_CAP=$2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 PUF_SCHED_WINDOW_US=300#" $SRC > $S; chmod +x $S
  rm -rf $R/$tag; timeout 900 $S $R/$tag 2>/dev/null; L=$R/$tag/run.log
  sps=$(python3 -c "
import re, statistics as st
s = open('$L', errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
print(round(st.median(v), 1) if v else 'none')")
  echo "L $1 [hot_cap=$2 window=300] sps_k=$sps $(tr '\r' '\n' < $L | grep SCHED_INFER | tail -1 | cut -d' ' -f3-) $(tr '\r' '\n' < $L | grep SCHED_STATS | tail -1 | grep -oE 'rt_us=[0-9.]+|step_us=[0-9.]+|busy_mean=[0-9.]+|hot_set_mean=[0-9.]+' | tr '\n' ' ') $(tr '\r' '\n' < $L | grep -m1 -oE 'Assertion.{0,50}|out of memory')" >> $T/LEVERS3.txt; }
run cap24 24
run cap32 32
run cap48 48
echo LEVERS3_DONE >> $T/LEVERS3.txt
