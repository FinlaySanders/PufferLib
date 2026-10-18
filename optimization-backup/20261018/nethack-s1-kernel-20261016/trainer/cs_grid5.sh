#!/bin/bash
# contiguous staging prototype (sched_v23cs): control mode 2, mode 3 default window, mode 3 window 300; 1.1M async 2048 agents
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh; BIN=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v23cs2
run() { tag=cs5_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22#$BIN#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=$2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $3#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  sps=$(python3 -c "
import re, statistics as st
s = open('$L', errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
print(round(st.median(v), 1) if v else 'none')")
  same=$(python3 -c "
import re
a = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('$R/full_lg_w64d_r1/run.log', errors='replace').read()))
b = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('$L', errors='replace').read()))
d = [k for k in a if b.get(k) != a[k]]
print(f'hashes {len(b)}/{len(a)} epochs, first diff ' + (min(d, key=int) if d else 'none'))")
  echo "C $1 [mode=$2 $3] sps_k=$sps $same $(tr '\r' '\n' < $L | grep SCHED_INFER | tail -1 | cut -d' ' -f3-) $(tr '\r' '\n' < $L | grep SCHED_STATS | tail -1 | grep -oE 'rt_us=[0-9.]+|busy_mean=[0-9.]+' | tr '\n' ' ') $(tr '\r' '\n' < $L | grep -m1 -oE 'contiguous staging.*|Assertion.{0,60}' | head -1)" >> $T/CS5.txt; }
run wc 3 "PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_WC=1"
run fused 3 "PUF_SCHED_WINDOW_US=300 PUF_MUON_FUSED_SMALL=64"
run batched 3 "PUF_SCHED_WINDOW_US=300 PUF_MUON_BATCHED=1"
run wcfused 3 "PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_WC=1 PUF_MUON_FUSED_SMALL=64"
echo CS5_DONE >> $T/CS5.txt
