#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; OVT=/puffertank/experiments/nethack-s1-kernel-20261016/overnight/OV.txt; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v67r
C="PUF_SCHED_HOT_CAP=12 PUF_SCHED_PWEIGHT=1.25 PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=ov_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#PUF_SCHED_HOT_CAP=12 PUF_SCHED_PWEIGHT=1.25 ##" -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#O=\$1; mkdir -p \$O#O=\$1; mkdir -p \$O \$O/state#" -e "s#--vec.total_agents=2048#--vec.total_agents=${6:-2048}#" -e "s#--train.horizon=128#--train.horizon=${5:-128}#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log
  python3 - $L $1 >> $OVT <<'PY'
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
RP="PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 PUF_PERF_START_WEIGHTS=$W PUF_PERF_FREEZE=1"
BEST="PUF_SCHED_PREFETCH=32 NH_POOL_BWD=2 NH_ENT_BWD_FUSED=1 PUF_SCHED_WINDOW_US=200"
R=/puffertank/experiments/nethack-24h-20261009/runs
bench() { # tag "extra env" -> one h512 bench run + a precise line (mean epoch over the 2nd half -> SPS)
  run $1 "$RP $BEST $2" "" "" 512
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, 1048.576/e, m}' >> $OVT
  grep -E "SCHED_WORKERS|SCHED_STEPCOST" $R/ov_$1/run.log | tail -2 | cut -c1-260 | sed 's/^/      /' >> $OVT
}
bench_a() { # tag "extra env" agents -> h512 bench run at a given agent count
  run $1 "$RP $BEST $2" "" "" 512 $3
  grep "^PERF_EPOCH" $R/ov_$1/run.log | awk -v t=$1 -v A=$3 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[NR]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{n=NR; if(n<4){print "   " t " FAILED epochs=" n; exit} x=0; for(i=int(n/2)+1;i<=n;i++)x+=s[i]; e=x/(n-int(n/2)); printf "   %-10s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f agents %d\n", t, 1000*e, A*0.512/e, m, A}' >> $OVT
  grep -E "SCHED_WORKERS|SCHED_STEPCOST|SCHED_PCORES" $R/ov_$1/run.log | tail -3 | cut -c1-240 | sed 's/^/      /' >> $OVT
}
