#!/bin/bash
# 5.0 shipped config (config/nethack.ini: 512 agents x h512, mb 4096, hidden 1024 = 15.6M params) on the mature champion replay.
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
PK=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64_15m.sh
RP15="PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240"; CK=/puffertank/docker/champion10_20261011/fixed/s3004/checkpoints/nethack/champ10f_s3004/0000000999817216.bin
echo "== 15M (5.0 shipped config, champion 15M weights in both) mature comparison start $(date -u +%T)" >> $RES
sp() { grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+ mean_turn=[0-9.]+" $2 | awk -v t=$1 '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[++c]=a[2]; if(a[1]=="mean_turn")m[c]=a[2]}} END{if(c<6){print "   " t " FAILED epochs=" c; exit} x=0;k=0; for(i=int(c/2)+1;i<c;i++){x+=s[i];k++} e=x/k; printf "   %-14s epoch2h %.1f ms -> %.1fK SPS | turns %s %s %s\n", t, 1000*e, 512*512/e/1000, m[1], m[2], m[3]}' >> $RES; }
f50() { local nm=$1 tree=$2 lib=$3; local OD=$D/runs/m15_$nm; rm -rf $OD; mkdir -p $OD
  (cd $D/$tree && env ${lib:+LD_LIBRARY_PATH=$lib} PUF_PERF_START_WEIGHTS=$CK NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 PUF_BATCH_REPLAY=1 $RP15 \
    timeout 1800 ./puffer_nethack_rp train --headless --base.seed=901 --base.run_id=$nm --base.checkpoint_dir=$OD/ckpt --base.log_dir=$OD/logs \
    --train.total_timesteps=$((512*512*30)) --base.eval_episodes=0 --base.load_model_path=$CK > $OD/run.log 2>&1)
  grep -m1 -aoE "Params +[0-9.]+[MK]|PERF_START_WEIGHTS loaded" $OD/run.log | sed "s/^/      $nm /" >> $RES; grep -a -c "PERF_START_WEIGHTS loaded" $OD/run.log | sed "s/^/      $nm weights_loaded=/" >> $RES; sp $nm $OD/run.log; }
fours() { local nm=$1; run m15_$nm "$RP15 PUF_PERF_START_WEIGHTS=$CK PUF_PERF_FREEZE=1 $BEST $NIGHT PUF_SCHED_HOT_CAP=16" "" "" 512 512; sp ours_$nm $R/ov_m15_$nm/run.log
  grep -a -m1 -oE "params=[0-9]+" $R/ov_m15_$nm/run.log | sed "s/^/      ours_$nm /" >> $RES; }
f50 rel_1 pr693-base ""; fours 1; f50 pr_1 pr693 ""; f50 prpk_1 pr693 $PK; f50 rel_2 pr693-base ""; fours 2; f50 pr_2 pr693 ""
echo M15_DONE >> $RES
