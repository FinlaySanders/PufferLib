#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v67r
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=cx_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#--vec.total_agents=2048#--vec.total_agents=${6:-2048}#" -e "s#--train.minibatch_size=4096#--train.minibatch_size=${7:-4096}#" -e "s#--train.horizon=128#--train.horizon=${5:-128}#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $T/CX.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
W=$(ls -1 /puffertank/experiments/nethack-24h-20261009/runs/fz_mature/checkpoints/*/*/*.bin | sort | tail -1)
RP="PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=20480 PUF_PERF_START_WEIGHTS=$W PUF_PERF_FREEZE=1"
FU="PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1 PUF_SCHED_WINDOW_US=200"
run a1024_m16k "$RP $FU" "" "" 512 1024 16384
run b1024_m32k "$RP $FU" "" "" 512 1024 32768
run c2048_m16k "$RP $FU" "" "" 512 2048 16384
run d2048_m32k "$RP $FU" "" "" 512 2048 32768
R=/puffertank/experiments/nethack-24h-20261009/runs
for t in a1024_m16k b1024_m32k c2048_m16k d2048_m32k; do printf "   %-11s " $t >> $T/CX.txt; grep -c "^PERF_EPOCH" $R/cx_$t/run.log | tr '\n' ' ' >> $T/CX.txt; grep -E "out of memory|Assert" $R/cx_$t/run.log | head -1 | cut -c1-100 | tr '\n' ' ' >> $T/CX.txt; grep "^PERF_EPOCH" $R/cx_$t/run.log | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="mean_turn")m=a[2]; if(a[1]=="seconds")s[NR]=a[2]}} END{n=NR; if(n<2){print ""; exit} t=0; for(i=int(n/2)+1;i<=n;i++)t+=s[i]; printf "epochs; mean_turn end %.0f; mean epoch(2nd half) %.1f ms\n", m, 1000*t/(n-int(n/2))}' >> $T/CX.txt; done
echo CX_DONE >> $T/CX.txt
