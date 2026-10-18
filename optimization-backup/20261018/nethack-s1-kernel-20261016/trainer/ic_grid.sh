#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v60i
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=ic_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $T/IC.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
fwd() { printf "   %-10s " $1 >> $T/IC.txt; grep -E "SCHED_INFER" $R/ic_$1/run.log | tail -20 | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="forwards")f+=a[2]; if(a[1]=="rows_per_forward")r+=a[2]; if(a[1]=="forward_us")u+=a[2]}; n++} END{printf "forwards/epoch %.0f rows %.0f forward_us %.0f\n", f/n, r/n, u/n}' >> $T/IC.txt; grep -E "ACTOR_CACHE|INTERFERE type" $R/ic_$1/run.log | head -1 | sed 's/^/      /' >> $T/IC.txt; }
for k in dram8 dram24 l2fit32 l2fit16; do run $k "PUF_GREEN_SM=32 PUF_INTERFERE=$k" "--base.async=0"; fwd $k; done
run pf_r1 "PUF_SCHED_PREFETCH=32" ""; fwd pf_r1
run ac16_r1 "PUF_SCHED_PREFETCH=32 PUF_ACTOR_CACHE_MB=16" ""; fwd ac16_r1
run pf_r2 "PUF_SCHED_PREFETCH=32" ""; fwd pf_r2
run ac16_r2 "PUF_SCHED_PREFETCH=32 PUF_ACTOR_CACHE_MB=16" ""; fwd ac16_r2
run ac8 "PUF_SCHED_PREFETCH=32 PUF_ACTOR_CACHE_MB=8" ""; fwd ac8
run ac32 "PUF_SCHED_PREFETCH=32 PUF_ACTOR_CACHE_MB=32" ""; fwd ac32
echo IC_DONE >> $T/IC.txt
