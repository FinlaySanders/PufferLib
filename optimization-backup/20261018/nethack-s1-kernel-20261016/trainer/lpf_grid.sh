#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
run() { tag=lpf_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v25lpf train --headless#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=4 PUF_SCHED_TRACE=1#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $2#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 "$2" >> $T/LPF.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
a = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('/puffertank/experiments/nethack-24h-20261009/runs/full_lg_w64d_r1/run.log', errors='replace').read()))
b = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)); d = [k for k in a if b.get(k) != a[k]]
g = [l for l in s.split('\n') if l.startswith('SCHED_GAME')][-1]
c = [l for l in s.split('\n') if l.startswith('SCHED_CORES')][-1]
print(f'{sys.argv[2]} [{sys.argv[3]}] SPS {st.median(v):.1f}K hashes {len(b)}/{len(a)} first diff {min(d, key=int) if d else "none"}')
print('   ' + g.split(' ', 2)[2]); print('   ' + c.split(' ', 2)[2])
PY
}
run ctrl_w600 "PUF_SCHED_WINDOW_US=600"
run lpf_w600 "PUF_SCHED_WINDOW_US=600 PUF_SCHED_LPF=1"
run lpf_w300 "PUF_SCHED_WINDOW_US=300 PUF_SCHED_LPF=1"
echo LPF_DONE >> $T/LPF.txt
