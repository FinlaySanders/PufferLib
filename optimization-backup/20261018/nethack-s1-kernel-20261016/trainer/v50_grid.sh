#!/bin/bash
# PufferLib 5.0 trainer (pr693 tree = 5.0 head with the merged cuBLAS fix), realistic scale: 2048/4096 agents, 4 buffers, horizon 128,
# minibatch 4096; 5.1M (hidden 512) and 1.1M (hidden 64) policies; bundled engine (fast-nle e7f6568) vs best5; 30M steps, 2 alternated reps
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=$T/V50GRID.txt; P=/puffertank/pr693; B5=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best5/build
export NETHACKDIR=$P/vendor/fast-nle/build/dat
run() { local tag=$1 h=$2 ag=$3 lib=$4; local O=$T/g_$tag; rm -rf $O; mkdir -p $O
  ( cd $P && env ${lib:+LD_LIBRARY_PATH=$lib} NH_MT2=1 timeout 900 ./puffer_nethack train --headless --base.seed=73 --base.run_id=$tag --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs \
      --policy.hidden_size=$h --vec.total_agents=$ag --vec.num_buffers=4 --train.horizon=128 --train.minibatch_size=4096 --train.total_timesteps=30000000 --base.eval_episodes=0 > $O/run.log 2>&1; echo $? > $O/rc )
  local ck=$(ls -t $O/ckpt/nethack/$tag/*.bin 2>/dev/null | head -1)
  local sps=$(grep -oE 'SPS\s+[0-9.]+K' $O/run.log | awk '{print $2}' | tr -d K | awk 'NR>1{a[NR]=$1} END{n=asort(a); if(n==0){print "na"; exit} s=0;c=0; for(i=int(n/2)+1;i<=n;i++){s+=a[i];c++} printf "%.1f", s/c}')
  echo "G $tag h=$h agents=$ag engine=${lib:+best5}${lib:-own} rc=$(cat $O/rc) sps_k=$sps sha=$(sha256sum "$ck" 2>/dev/null | cut -c1-16)" >> $R; }
for r in 1 2; do for cfg in "512 2048" "512 4096" "64 2048" "64 4096"; do set -- $cfg
  run own_h$1_a$2_r$r $1 $2 ""; run best5_h$1_a$2_r$r $1 $2 $B5; done; done
python3 - $R <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list); H = collections.defaultdict(set)
for l in open(sys.argv[1]):
    m = re.match(r'G \S+ h=(\d+) agents=(\d+) engine=(\w+) rc=\d+ sps_k=([\d.]+) sha=(\S*)', l)
    if m: R[(m.group(1), m.group(2), m.group(3))].append(float(m.group(4))); H[(m.group(1), m.group(2))].add(m.group(5))
for h, name in (('512', '5.1M'), ('64', '1.1M')):
    for ag in ('2048', '4096'):
        o, b = R.get((h, ag, 'own')), R.get((h, ag, 'best5'))
        if o and b: print(f'V50GRID {name} params, {ag} agents: 5.0 engine {st.mean(o):.1f}K -> best5 {st.mean(b):.1f}K SPS ({100*(st.mean(b)/st.mean(o)-1):+.1f}%), checkpoint hashes {sorted(H[(h, ag)])}')
PY
echo V50GRID_DONE >> $R
