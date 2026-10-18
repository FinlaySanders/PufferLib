#!/bin/bash
# Fact check: (1) which libnethack loads under LD_LIBRARY_PATH; (2) the PR693 report's young-regime shipped-config numbers with these binaries.
D=/puffertank/experiments/v50-mature-20261018; RES=$D/RESULTS.txt; PK=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
until grep -q TRACE15_DON[E] $RES; do sleep 5; done
echo "== fact check start $(date -u +%T)" >> $RES
(cd $D/pr693 && env LD_LIBRARY_PATH=$PK LD_DEBUG=libs NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat timeout 15 ./puffer_nethack_rp train --headless --base.eval_episodes=0 --train.total_timesteps=1000000 --base.checkpoint_dir=$D/runs/ldtest --base.log_dir=$D/runs/ldtest 2>&1 | grep -m2 "calling init:.*libnethack\|trying file=.*libnethack" | sed 's/^/   ldcheck pk: /' >> $RES)
(cd $D/pr693 && env LD_DEBUG=libs NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat timeout 15 ./puffer_nethack_rp train --headless --base.eval_episodes=0 --train.total_timesteps=1000000 --base.checkpoint_dir=$D/runs/ldtest --base.log_dir=$D/runs/ldtest 2>&1 | grep -m1 "calling init:.*libnethack" | sed 's/^/   ldcheck bundled: /' >> $RES)
sleep 5
young() { local nm=$1 tree=$2 lib=$3; local OD=$D/runs/young_$nm; rm -rf $OD; mkdir -p $OD
  (cd $D/$tree && env ${lib:+LD_LIBRARY_PATH=$lib} NETHACKDIR=$D/pr693/vendor/fast-nle/build/dat timeout 900 ./puffer_nethack_rp train --headless --base.seed=73 --base.run_id=$nm \
    --base.checkpoint_dir=$OD/ckpt --base.log_dir=$OD/logs --train.total_timesteps=5000000 --base.eval_episodes=0 > $OD/run.log 2>&1)
  local med=$(tr '\r' '\n' < $OD/run.log | grep -aoE "SPS +[0-9.]+K" | awk '{print $2}' | tr -d K | awk '{v[NR]=$1} END{n=NR; asort(v); print v[int(n/2)+1]}')
  grep -aoE "PERF_EPOCH epoch=[0-9]+ steps=[0-9]+ seconds=[0-9.]+ mean_turn=[0-9.]+" $OD/run.log | awk -v t=$nm -v med=$med '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="seconds")s[++c]=a[2]; if(a[1]=="mean_turn")m=a[2]}} END{x=0;k=0; for(i=int(c/2)+1;i<c;i++){x+=s[i];k++} printf "   young_%-10s epochs %d epoch2h %.0f ms -> %.1fK SPS (dashboard median %sK) mean_turn %.0f\n", t, c, 1000*x/k, 262.144/(x/k), med, m}' >> $RES; }
young rel pr693-base ""; young pr pr693 ""; young prpk pr693 $PK
echo FACTCHECK_DONE >> $RES
