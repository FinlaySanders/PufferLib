#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v34
run() { tag=v34_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=$2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $3#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/V34.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
a = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('/puffertank/experiments/nethack-24h-20261009/runs/full_lg_w64d_r1/run.log', errors='replace').read()))
b = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)); d = [k for k in a if b.get(k) != a[k]]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K hashes {len(b)}/{len(a)} first diff {min(d, key=int) if d else "none"}')
for k in ("SCHED_WORKERS", "SCHED_STEPCOST", "SCHED_GAME", "SCHED_DELTA"):
    for l in [l for l in s.split('\n') if l.startswith(k)][-1:]: print('   ' + l.split(' ', 2)[2])
PY
}
C="PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause"
run m5verify 5 "$C PUF_SCHED_WINDOW_US=300 PUF_SCHED_DELTA_VERIFY=1"
for r in 1 2 3; do
  run m3_r$r 3 "$C PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1"
  run m5w300_r$r 5 "$C PUF_SCHED_WINDOW_US=300"
  run m5w150_r$r 5 "$C PUF_SCHED_WINDOW_US=150"
done
run m5w300_trace 5 "$C PUF_SCHED_WINDOW_US=300 PUF_SCHED_TRACE=1"
run m5w150_trace 5 "$C PUF_SCHED_WINDOW_US=150 PUF_SCHED_TRACE=1"
echo V34_DONE >> $T/V34.txt
