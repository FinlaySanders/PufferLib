#!/bin/bash
# Mature-to-mature: PufferLib 5.0 trainer (as released / + PR693 / + pk_lg engine) vs our full stack, same replayed champion games
# (skip 10240 frames), 1.1M model (hidden 64 x 4 layers), minibatch 4096, at two configs 5.0 can run: 512 x h512 (its default) and 2048 x h128.
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; CC=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
PK=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v79s
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/night.env
echo "== v50 mature comparison start $(date -u +%T)" >> $RES
sps() { awk -v t=$1 -v A=$2 -v H=$3 '/^PERF_EPOCH/{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[++n]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{if(n<6){print "   " t " FAILED epochs=" n; exit} x=0; k=0; for(i=int(n/2)+1;i<n;i++){x+=s[i];k++} e=x/k; printf "   %-24s epoch2h %.1f ms -> %.1fK SPS  mean_turn %.0f\n", t, 1000*e, A*H/e/1000, m}' $4 >> $RES; }
v50() { local tag=$1 tree=$2 lib=$3 A=$4 H=$5; local O=$D/runs/$tag; rm -rf $O; mkdir -p $O
  (cd $D/$tree && env ${lib:+LD_LIBRARY_PATH=$lib} NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 PUF_BATCH_REPLAY=1 PUF_ACTION_REPLAY=$CC/actions PUF_REPLAY_SKIP=10240 \
    timeout 1200 ./puffer_nethack_rp train --headless --base.seed=901 --base.run_id=$tag --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs --policy.hidden_size=64 --policy.num_layers=4 \
    --vec.total_agents=$A --vec.num_buffers=4 --train.horizon=$H --train.minibatch_size=4096 --train.total_timesteps=$((A*H*30)) --base.eval_episodes=0 > $O/run.log 2>&1)
  sps $tag $A $H $O/run.log; grep -m3 "^PERF_EPOCH" $O/run.log | grep -oE "epoch=[0-9]+|mean_turn=[0-9.]+" | paste -sd' ' | sed "s/^/      turns /" >> $RES; }
ours() { local tag=$1 A=$2 H=$3; local SV=$SRC; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64_30.sh
  sed "s#--train.total_timesteps=39321600#--train.total_timesteps=$((A*H*30))#" /tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh > $SRC
  run v50_$tag "$RP $BEST $NIGHT PUF_SCHED_HOT_CAP=16" "" "" $H $A; SRC=$SV
  sps ours_$tag $A $H $R/ov_v50_$tag/run.log; grep -m3 "^PERF_EPOCH" $R/ov_v50_$tag/run.log | grep -oE "epoch=[0-9]+|mean_turn=[0-9.]+" | paste -sd' ' | sed "s/^/      turns /" >> $RES; }
# config A: 512 agents x horizon 512 (5.0 default scale)
v50 A_rel_1 pr693-base "" 512 512; ours A_1 512 512; v50 A_pr_1 pr693 "" 512 512; v50 A_prpk_1 pr693 $PK 512 512; v50 A_rel_2 pr693-base "" 512 512; ours A_2 512 512
# config B: 2048 agents x horizon 128
v50 B_rel_1 pr693-base "" 2048 128; ours B_1 2048 128; v50 B_pr_1 pr693 "" 2048 128; v50 B_prpk_1 pr693 $PK 2048 128; v50 B_rel_2 pr693-base "" 2048 128; ours B_2 2048 128
echo V50_DONE >> $RES
