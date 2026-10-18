#!/bin/bash
# GPU time per epoch, 512 x h512 mature replay: 5.0 + PR693 + pk_lg engine vs our full stack (nsys node traces).
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
PK=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
until grep -q V50_DON[E] $RES; do sleep 5; done
echo "== v50 traces start $(date -u +%T)" >> $RES
O=$D/runs/trace_v50pk; rm -rf $O; mkdir -p $O
(cd $D/pr693 && env LD_LIBRARY_PATH=$PK NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 PUF_BATCH_REPLAY=1 PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 \
  timeout 900 nsys profile --trace=cuda --cuda-graph-trace=node --sample=none --cpuctxsw=none --delay=25 --duration=4 --force-overwrite=true -o $O/trace \
  ./puffer_nethack_rp train --headless --base.seed=901 --base.run_id=tr --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs --policy.hidden_size=64 --policy.num_layers=4 \
  --vec.total_agents=512 --vec.num_buffers=4 --train.horizon=512 --train.minibatch_size=4096 --train.total_timesteps=$((512*512*40)) --base.eval_episodes=0 > $O/run.log 2>&1)
nsys export --type sqlite --force-overwrite true -o $O/trace.sqlite $O/trace.nsys-rep > /dev/null 2>&1
E=$(grep -oE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+" $O/run.log | awk -F'seconds=' '{s[NR]=$2} END{x=0;k=0;for(i=int(NR/2);i<NR;i++){x+=s[i];k++} print x/k}')
python3 $D/gpu_attr.py $O/trace.sqlite $E v50+pk_lg >> $RES 2>&1
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
NS="nsys profile --trace=cuda --cuda-graph-trace=node --capture-range=cudaProfilerApi --capture-range-end=stop-shutdown --sample=none --cpuctxsw=none --force-overwrite=true"
tg=ov_v50_trace_ours; S=$T/run_$tg.sh
sed -e "s#PUF_SCHED_HOT_CAP=12 PUF_SCHED_PWEIGHT=1.25 ##" -e "s#--train.total_timesteps=39321600#--train.total_timesteps=$((512*512*40))#" -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$NS -o $R/$tg/trace $B train --headless#" -e "s#O=\$1; mkdir -p \$O#O=\$1; mkdir -p \$O \$O/state#" -e "s#--vec.total_agents=2048#--vec.total_agents=512#" -e "s#--train.horizon=128#--train.horizon=512#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $RP $BEST $NIGHT PUF_SCHED_HOT_CAP=16 PUF_SIZE_CAPTURE=1 BENCH_CAPTURE_START=20 BENCH_CAPTURE_END=28#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" $SRC > $S; chmod +x $S
rm -rf "${R:?}/${tg:?}"; mkdir -p $R/$tg; timeout 900 $S "$R/$tg" > /dev/null 2>&1
nsys export --type sqlite --force-overwrite true -o $R/$tg/trace.sqlite $R/$tg/trace.nsys-rep > /dev/null 2>&1
E=$(grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+" $R/$tg/run.log | awk -F'seconds=' '{s[NR]=$2} END{x=0;k=0;for(i=int(NR/2);i<NR;i++){x+=s[i];k++} print x/k}')
python3 $D/gpu_attr.py $R/$tg/trace.sqlite $E ours >> $RES 2>&1
echo V50_TRACE_DONE >> $RES
