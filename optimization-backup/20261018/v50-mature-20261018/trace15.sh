#!/bin/bash
# nsys of the 15M shipped config: 5.0 + PR693 + pk_lg vs ours (both champion weights), kernel time per epoch by kernel name.
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
PK=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build; CK=/puffertank/docker/champion10_20261011/fixed/s3004/checkpoints/nethack/champ10f_s3004/0000000999817216.bin
until grep -q M15_DON[E] $RES; do sleep 5; done
echo "== 15M traces start $(date -u +%T)" >> $RES
O=$D/runs/trace15_v50pk; rm -rf $O; mkdir -p $O
(cd $D/pr693 && env LD_LIBRARY_PATH=$PK PUF_PERF_START_WEIGHTS=$CK NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 PUF_BATCH_REPLAY=1 PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 \
  timeout 900 nsys profile --trace=cuda --cuda-graph-trace=node --sample=none --cpuctxsw=none --delay=40 --duration=6 --force-overwrite=true -o $O/trace \
  ./puffer_nethack_rp train --headless --base.seed=901 --base.run_id=tr15 --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs --train.total_timesteps=$((512*512*40)) --base.eval_episodes=0 > $O/run.log 2>&1)
nsys export --type sqlite --force-overwrite true -o $O/trace.sqlite $O/trace.nsys-rep > /dev/null 2>&1
EA=$(grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+" $O/run.log | awk -F'seconds=' '{s[NR]=$2} END{x=0;k=0;for(i=int(NR/2);i<NR;i++){x+=s[i];k++} print x/k}')
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64_15m.sh
NS="nsys profile --trace=cuda --cuda-graph-trace=node --capture-range=cudaProfilerApi --capture-range-end=stop-shutdown --sample=none --cpuctxsw=none --force-overwrite=true"
tg=ov_trace15_ours; S2=$T/run_$tg.sh
sed -e "s#PUF_SCHED_HOT_CAP=12 PUF_SCHED_PWEIGHT=1.25 ##" -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$NS -o $R/$tg/trace $B train --headless#" -e "s#O=\$1; mkdir -p \$O#O=\$1; mkdir -p \$O \$O/state#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 PUF_PERF_START_WEIGHTS=$CK PUF_PERF_FREEZE=1 $BEST $NIGHT PUF_SCHED_HOT_CAP=16 PUF_SIZE_CAPTURE=1 BENCH_CAPTURE_START=12 BENCH_CAPTURE_END=15#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#PUF_LIVE_PROOF=1 ##" $SRC > $S2; chmod +x $S2
rm -rf "${R:?}/${tg:?}"; mkdir -p $R/$tg; timeout 900 $S2 "$R/$tg" > /dev/null 2>&1
nsys export --type sqlite --force-overwrite true -o $R/$tg/trace.sqlite $R/$tg/trace.nsys-rep > /dev/null 2>&1
EB=$(grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+" $R/$tg/run.log | awk -F'seconds=' '{s[NR]=$2} END{x=0;k=0;for(i=int(NR/2);i<NR;i++){x+=s[i];k++} print x/k}')
WA=$(python3 -c "import sqlite3;db=sqlite3.connect('$O/trace.sqlite');a,b=db.execute('select min(start),max(end) from CUPTI_ACTIVITY_KIND_KERNEL').fetchone();print((b-a)/1e9)")
WB=$(python3 -c "import sqlite3;db=sqlite3.connect('$R/$tg/trace.sqlite');a,b=db.execute('select min(start),max(end) from CUPTI_ACTIVITY_KIND_KERNEL').fetchone();print((b-a)/1e9)")
echo "   trace15 epochs: 5.0+pk epoch ${EA}s window ${WA}s | ours epoch ${EB}s window ${WB}s" >> $RES
python3 $D/train_attr.py $O/trace.sqlite $(python3 -c "print($WA/$EA)") $R/$tg/trace.sqlite $(python3 -c "print($WB/$EB)") >> $RES 2>&1
echo TRACE15_DONE >> $RES
