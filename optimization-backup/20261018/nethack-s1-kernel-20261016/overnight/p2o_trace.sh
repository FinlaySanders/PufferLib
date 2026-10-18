#!/bin/bash
# Phase 2o-trace: nsys node trace of the night config + NH_FWD_BRANCH on the mature bench (epochs 20-22): per-kernel forward anatomy.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v73b
. $O/night.env
A=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/attr
NS="nsys profile --trace=cuda --cuda-graph-trace=node --capture-range=cudaProfilerApi --capture-range-end=stop-shutdown --sample=none --cpuctxsw=none --force-overwrite=true"
echo "== phase 2o-trace start $(date -u +%T)" >> $OVT
tag=ov_o_trace; S=$T/run_$tag.sh
sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$NS -o $R/$tag/trace $B train --headless#" -e "s#O=\$1; mkdir -p \$O#O=\$1; mkdir -p \$O \$O/state#" -e "s#--train.horizon=128#--train.horizon=512#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $RP $BEST $NIGHT NH_FWD_BRANCH=1 PUF_SIZE_CAPTURE=1 BENCH_CAPTURE_START=20 BENCH_CAPTURE_END=22#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" $SRC > $S; chmod +x $S
rm -rf "${R:?}/${tag:?}"; mkdir -p $R/$tag; timeout 900 $S "$R/$tag" > /dev/null 2>&1
nsys export --type sqlite --force-overwrite true -o $R/$tag/trace.sqlite $R/$tag/trace.nsys-rep > /dev/null 2>&1
python3 $A/fwd_attr.py $R/$tag/trace.sqlite night_br > $O/TRACE_O.txt 2>&1
head -30 $O/TRACE_O.txt | sed 's/^/      /' >> $OVT
echo P2O_DONE >> $OVT
