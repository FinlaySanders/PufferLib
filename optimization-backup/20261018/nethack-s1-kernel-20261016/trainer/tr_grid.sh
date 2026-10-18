#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v56g
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
A=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/attr
NS="nsys profile --trace=cuda --cuda-graph-trace=node --capture-range=cudaProfilerApi --capture-range-end=stop-shutdown --sample=none --cpuctxsw=none --force-overwrite=true"
run() { tag=tr_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$NS -o $R/$tag/trace $B train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2 PUF_SIZE_CAPTURE=1 BENCH_CAPTURE_START=60 BENCH_CAPTURE_END=62#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; mkdir -p $R/$tag; timeout 900 $S "$R/$tag" > /dev/null 2>&1
  nsys export --type sqlite --force-overwrite true -o $R/$tag/trace.sqlite $R/$tag/trace.nsys-rep > /dev/null 2>&1
  python3 $A/fwd_attr.py $R/$tag/trace.sqlite $1 >> $T/TR.txt 2>&1
}
run t32 "PUF_GREEN_SM=32 PUF_GREEN_TRAIN=1" ""
run sync32 "PUF_GREEN_SM=32" "--base.async=0"
run shared "" ""
run sync128 "" "--base.async=0"
echo TR_DONE >> $T/TR.txt
