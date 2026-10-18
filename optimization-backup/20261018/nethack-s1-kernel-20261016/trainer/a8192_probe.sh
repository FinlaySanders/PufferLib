#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v34
until grep -q V37_DONE $T/V37.txt; do sleep 5; done
C="PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=a8k_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" \
      -e "s#--vec.total_agents=2048#--vec.total_agents=$2#" -e "s#--train.minibatch_size=4096#--train.minibatch_size=$3#" -e "s#--vec.num_buffers=4#--vec.num_buffers=$4#" -e "s#--train.total_timesteps=39321600#--train.total_timesteps=$5#" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/A8K.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
vr = re.findall(r'VRAM:\s+([\d.]+)/', s); err = [l for l in s.split('\n') if 'Assertion' in l or 'out of memory' in l.lower()][:1]
print(f'{sys.argv[2]}: SPS {st.median(v) if v else 0:.1f}K epoch {1e3*st.median(ep) if ep else 0:.0f} ms VRAM {vr[-1] if vr else "?"}G epochs {len(re.findall("PERF_EPOCH", s))} {err[0][-160:] if err else ""}')
PY
}
run base2048 2048 4096 4 39321600
run a8192_mb32k_nb16 8192 32768 16 62914560
run a8192_mb16k_nb16 8192 16384 16 62914560
run a8192_mb32k_nb4 8192 32768 4 62914560
echo A8K_DONE >> $T/A8K.txt
