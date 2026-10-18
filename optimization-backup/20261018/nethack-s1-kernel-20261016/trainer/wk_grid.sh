#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
run() { tag=wk_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v25wk train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=4 PUF_SCHED_TRACE=1#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $2#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 "$2 $3" >> $T/WK.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
w = [l for l in s.split('\n') if l.startswith('SCHED_WORKERS')][-3:]
print(f'{sys.argv[2]} [{sys.argv[3]}] SPS {st.median(v):.1f}K')
for l in w: print('   ' + l.split(' ', 2)[2])
PY
}
run async_w600 "PUF_SCHED_WINDOW_US=600" ""
run async_w300_lpf "PUF_SCHED_WINDOW_US=300 PUF_SCHED_LPF=1" ""
run sync_w600 "PUF_SCHED_WINDOW_US=600" "--base.async=0"
echo WK_DONE >> $T/WK.txt
