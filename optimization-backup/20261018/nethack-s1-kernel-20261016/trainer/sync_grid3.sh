#!/bin/bash
# rollout alone vs training alone: async off, same configs as the best async runs (1.1M, 2048 agents)
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
run() { tag=sy_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$2 train --headless --base.async=0#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=$3#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $4#" -e "s#PUF_SCHED_HOT_CAP=12#$5#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/SYNC3.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
ev = [float(x) / (1000 if u == 'ms' else 1) for x, u in re.findall(r'Evaluate\s+([\d.]+)(ms|s)\b', s)]
tr = [float(x) / (1000 if u == 'ms' else 1) for x, u in re.findall(r'Train\s+([\d.]+)(ms|s)\b', s)]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]
sps = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]
h = len(ev) // 2; e2 = st.median(ev[h:]) if ev else 0; t2 = st.median(tr[h:]) if tr else 0
eps = st.median(ep[len(ep)//2:]) if ep else 0
print(f'S {sys.argv[2]}: SPS {st.median(sps[len(sps)//2:]):.1f}K, epoch {eps*1e3:.0f} ms; dashboard window: rollout {e2*1e3:.0f} ms vs train {t2*1e3:.0f} ms (share {100*e2/(e2+t2):.0f}% rollout)'
      + (f' -> rollout alone ~{eps * e2 / (e2 + t2) * 1e3:.0f} ms/epoch = {262144 / (eps * e2 / (e2 + t2)) / 1e3:.0f}K steps/s, train alone ~{eps * t2 / (e2 + t2) * 1e3:.0f} ms/epoch' if eps and e2 + t2 else ''))
PY
}
run c24w600 /puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v24dl 4 "PUF_SCHED_WINDOW_US=600" "PUF_SCHED_HOT_CAP=24"
run c48w600 /puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v24dl 4 "PUF_SCHED_WINDOW_US=600" "PUF_SCHED_HOT_CAP=48"
run c96w600 /puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v24dl 4 "PUF_SCHED_WINDOW_US=600" "PUF_SCHED_HOT_CAP=96"
run c96w300 /puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v24dl 4 "PUF_SCHED_WINDOW_US=300" "PUF_SCHED_HOT_CAP=96"
echo SYNC3_DONE >> $T/SYNC3.txt
