#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v66e
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=fz_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#--train.total_timesteps=39321600#--train.total_timesteps=${5:-39321600}#" -e "s#--base.checkpoint_interval=0#--base.checkpoint_interval=100#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $T/FZ.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
CK=/puffertank/experiments/nethack-24h-20261009/runs/fz_mature/checkpoints
run mature "PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" "" "" 209715200
W=$(ls -1 $CK/*/*/*.bin 2>/dev/null | sort | tail -1); echo "mature checkpoint: $W" >> $T/FZ.txt
[ -n "$W" ] || { echo "NO CHECKPOINT" >> $T/FZ.txt; echo FZ_DONE >> $T/FZ.txt; exit 1; }
F="PUF_PERF_START_WEIGHTS=$W PUF_PERF_FREEZE=1"
for rep in 1 2; do
  run base_$rep "$F" ""
  run pf_$rep "$F PUF_SCHED_PREFETCH=32" ""
  run pool_$rep "$F PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2" ""
  run fused_$rep "$F PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1" ""
done
R=/puffertank/experiments/nethack-24h-20261009/runs
for t in base_1 pf_1 pool_1 fused_1 base_2 pf_2 pool_2 fused_2; do printf "   %-8s " $t >> $T/FZ.txt; grep "^PERF_EPOCH" $R/fz_$t/run.log | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="mean_turn")m[NR]=a[2]}} END{printf "mean_turn ep75 %.0f ep149 %.0f ", m[76], m[NR]}' >> $T/FZ.txt; grep -E "SCHED_INFER" $R/fz_$t/run.log | tail -20 | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="forward_us")u+=a[2]}; n++} END{printf "forward_us %.0f\n", u/n}' >> $T/FZ.txt; done
echo FZ_DONE >> $T/FZ.txt
