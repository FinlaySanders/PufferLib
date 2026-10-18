#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
run() { tag=v28_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v28 train --headless $4#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=$2 PUF_SCHED_TRACE=1#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $3#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/V28.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K')
for k in ('SCHED_WORKERS', 'SCHED_STEPCOST'):
    for l in [l for l in s.split('\n') if l.startswith(k)][-2:]: print('   ' + l.split(' ', 2)[2])
PY
}
run m3w300_async 3 "PUF_SCHED_WINDOW_US=300" ""
run m3w300_sync 3 "PUF_SCHED_WINDOW_US=300" "--base.async=0"
run m4w600_async 4 "PUF_SCHED_WINDOW_US=600" ""
echo V28_DONE >> $T/V28.txt
