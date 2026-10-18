#!/bin/bash
# Phase 9: nsys trace of the near-zero mock forward (final config): itemise the ~94 us of per-forward plumbing (copies, gathers, launch, D2H).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v78e
. $O/night.env
NS="nsys profile --trace=cuda,osrt --cuda-graph-trace=node --capture-range=cudaProfilerApi --capture-range-end=stop-shutdown --sample=none --cpuctxsw=none --force-overwrite=true"
echo "== phase 9 (trace of mock-forward plumbing) start $(date -u +%T)" >> $OVT
tag=ov_t9_mock; S=$T/run_$tag.sh
sed -e "s#PUF_SCHED_HOT_CAP=12 PUF_SCHED_PWEIGHT=1.25 ##" -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$NS -o $R/$tag/trace $B train --headless#" -e "s#O=\$1; mkdir -p \$O#O=\$1; mkdir -p \$O \$O/state#" -e "s#--train.horizon=128#--train.horizon=512#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $RP $BEST $NIGHT PUF_SCHED_HOT_CAP=16 PUF_SCHED_MOCK_FORWARD=1 PUF_SCHED_MOCK_ITERS=64 PUF_SIZE_CAPTURE=1 BENCH_CAPTURE_START=20 BENCH_CAPTURE_END=21#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" $SRC > $S; chmod +x $S
rm -rf "${R:?}/${tag:?}"; mkdir -p $R/$tag; timeout 900 $S "$R/$tag" > /dev/null 2>&1
nsys export --type sqlite --force-overwrite true -o $R/$tag/trace.sqlite $R/$tag/trace.nsys-rep > /dev/null 2>&1
ls -la $R/$tag/trace.sqlite >> $OVT 2>&1
echo P9_DONE >> $OVT
