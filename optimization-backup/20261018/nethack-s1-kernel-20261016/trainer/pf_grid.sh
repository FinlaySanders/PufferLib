#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v58p
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=pf_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $T/PF.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
run ref_r1 "" ""
run pf32_r1 "PUF_SCHED_PREFETCH=32" ""
run ref_r2 "" ""
run pf32_r2 "PUF_SCHED_PREFETCH=32" ""
run pf16 "PUF_SCHED_PREFETCH=16" ""
run pf64 "PUF_SCHED_PREFETCH=64" ""
run pf32_det "PUF_SCHED_PREFETCH=32" "" proof
R=/puffertank/experiments/nethack-24h-20261009/runs
for t in pf_ref_r1 pf_pf32_r1 pf_ref_r2 pf_pf32_r2 pf_pf16 pf_pf64; do printf "%-11s " $t; grep -E "SCHED_INFER" $R/$t/run.log | tail -20 | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="forwards")f+=a[2]; if(a[1]=="rows_per_forward")r+=a[2]; if(a[1]=="forward_us")u+=a[2]}; n++} END{printf "forwards/epoch %.0f rows %.0f forward_us %.0f ", f/n, r/n, u/n}'; grep SCHED_PREFETCH $R/$t/run.log | tail -1 | awk '{print $NF}'; echo; done >> $T/PF.txt
python3 - >> $T/PF.txt <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/{t}/run.log', errors='replace').read()))
a, b = h('gr_ref_det'), h('pf_pf32_det')
print(f'normal vs prefetch-32 live digest: diffs {sum(a[k] != b.get(k) for k in a)} of {len(a)}')
PY
echo PF_DONE >> $T/PF.txt
