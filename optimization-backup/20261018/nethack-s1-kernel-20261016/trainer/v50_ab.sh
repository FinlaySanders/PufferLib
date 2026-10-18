#!/bin/bash
# PufferLib 5.0 (pr693 tree = 5.0 head incl. the merged cuBLAS fix) shipped config: bundled engine (fast-nle e7f6568) vs best5 swapped in
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=$T/V50.txt; P=/puffertank/pr693; B5=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best5/build
until grep -q 'DONE tb_best5_w1024_r1' $T/ab_best5.log; do sleep 10; done
export NETHACKDIR=$P/vendor/fast-nle/build/dat
run() { local tag=$1 steps=$2 lib=$3; local O=$T/v50_$tag; rm -rf $O; mkdir -p $O
  ( cd $P && env ${lib:+LD_LIBRARY_PATH=$lib} NH_MT2=1 timeout 1500 ./puffer_nethack train --headless --base.seed=73 --base.run_id=$tag --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs --train.total_timesteps=$steps --base.eval_episodes=100 > $O/run.log 2>&1; echo $? > $O/rc )
  local ck=$(ls -t $O/ckpt/nethack/$tag/*.bin 2>/dev/null | head -1)
  local sps=$(grep -oE 'SPS\s+[0-9.]+K' $O/run.log | awk '{print $2}' | tr -d K | awk 'NR>1{a[NR]=$1} END{n=asort(a); if(n==0){print "na"; exit} s=0;c=0; for(i=int(n/2)+1;i<=n;i++){s+=a[i];c++} printf "%.1fK", s/c}')
  echo "V50 $tag rc=$(cat $O/rc) steps=$steps sps_median_half=$sps sha=$(sha256sum "$ck" 2>/dev/null | cut -c1-16) score=$(grep -oE 'score[: ]+[0-9.]+' $O/run.log | tail -1 | awk '{print $NF}') engine=$(grep -c . /dev/null)${lib:+best5}" >> $R; }
run own_5m 5000000 ""; run best5_5m 5000000 $B5
for r in 1 2; do run own_20m_$r 20000000 ""; run best5_20m_$r 20000000 $B5; done
echo V50_DONE >> $R
