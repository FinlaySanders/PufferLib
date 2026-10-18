#!/bin/bash
# our full stack (sched_v22 + pk_lg, async on, horizon 128) minibatch sweep; SPS = median of late dashboard readings
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
for mb in 16384 65536 8192 32768; do for a in 2048 4096 8192; do for h in 512 64; do
  [ $a = 8192 ] && [ $mb -lt 16384 ] && continue
  tag=full_lg_a${a}_h${h}_mb${mb}; S=$T/run_$tag.sh
  sed -e "s#--vec.total_agents=2048#--vec.total_agents=$a#" -e "s#--policy.hidden_size=64#--policy.hidden_size=$h#" -e "s#--train.total_timesteps=39321600#--train.total_timesteps=41943040#" -e "s#--train.minibatch_size=4096#--train.minibatch_size=$mb#" $SRC > $S; chmod +x $S
  rm -rf $R/$tag; timeout 900 $S $R/$tag 2>/dev/null
  sps=$(python3 -c "
import re, statistics as st
s = open('$R/$tag/run.log', errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v) // 2:]
print(round(st.median(v), 1) if v else 'none')")
  echo "G $tag agents=$a hidden=$h mb=$mb sps_k=$sps $(tr '\r' '\n' < $R/$tag/run.log | grep -oE 'GPU: +[0-9]+%' | tail -1 | tr -s ' ') $(tr '\r' '\n' < $R/$tag/run.log | grep -oE 'Steps +[0-9.]+M' | tail -1 | tr -s ' ') $(tr '\r' '\n' < $R/$tag/run.log | grep -m1 -oE 'out of memory|Assertion.{0,60}' | head -1)" >> $T/MB_GRID.txt
done; done; done
echo MB_GRID_DONE >> $T/MB_GRID.txt
