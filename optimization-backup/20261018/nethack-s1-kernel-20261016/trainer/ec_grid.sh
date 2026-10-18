#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v65e
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=ec_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $T/EC.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
run check "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=2 NH_GRAD_PIPELINE=0" ""
grep ENT_BWD_CHECK $R/ec_check/run.log | sed -n '1p;3p;50p;$p' | cut -c1-900 >> $T/EC.txt
grep -c ENT_BWD_CHECK $R/ec_check/run.log >> $T/EC.txt
run fused_r1 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" ""
run base_r1 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2" ""
run fused_r2 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" ""
run base_r2 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2" ""
run fsync "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" "--base.async=0"
run bsync "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2" "--base.async=0"
run fdet1 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" "" proof
run fdet2 "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" "" proof
python3 - >> $T/EC.txt <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/{t}/run.log', errors='replace').read()))
a, b, c = h('ec_fdet1'), h('ec_fdet2'), h('gr_ref_det')
print(f'fused determinism run1 vs run2: diffs {sum(a[k] != b.get(k) for k in a)} of {len(a)}; fused vs unfused: first diff epoch {min([int(k) for k in a if a[k] != c.get(k)], default=-1)}')
PY
echo EC_DONE >> $T/EC.txt
