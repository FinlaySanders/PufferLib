#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v33
run() { tag=v33_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=$2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $3#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/V33.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
a = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('/puffertank/experiments/nethack-24h-20261009/runs/full_lg_w64d_r1/run.log', errors='replace').read()))
b = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)); d = [k for k in a if b.get(k) != a[k]]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K hashes {len(b)}/{len(a)} first diff {min(d, key=int) if d else "none"}')
for k in ("SCHED_WORKERS", "SCHED_STEPCOST", "SCHED_GAME"):
    for l in [l for l in s.split('\n') if l.startswith(k)][-1:]: print('   ' + l.split(' ', 2)[2])
PY
}
W="PUF_SCHED_WINDOW_US=300 PUF_SCHED_LF=1 PUF_SCHED_STAGE_NT=1 PUF_SCHED_LAG_K=1.5"
for r in 1 2 3; do
  run base_r$r 3 "$W"
  run poll_r$r 3 "$W PUF_SCHED_FWD_POLL=1"
  run slotw_r$r 3 "$W PUF_SCHED_SLOT_WAIT=tpause"
  run both_r$r 3 "$W PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause"
done
run both_trace 3 "$W PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_TRACE=1"
run base_trace 3 "$W PUF_SCHED_TRACE=1"
echo V33_DONE >> $T/V33.txt
