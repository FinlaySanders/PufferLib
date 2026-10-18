#!/bin/bash
# our full stack (sched_v22 + pk_lg, async on) at 4096/8192 agents x hidden 512/64, 2 reps interleaved; SPS = median of late dashboard readings
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
for r in 1 2; do for a in 4096 8192; do for h in 512 64; do
  tag=full_lg_a${a}_h${h}_r$r; S=$T/run_$tag.sh
  sed -e "s#--vec.total_agents=2048#--vec.total_agents=$a#" -e "s#--policy.hidden_size=64#--policy.hidden_size=$h#" -e "s#--train.total_timesteps=39321600#--train.total_timesteps=41943040#" $SRC > $S; chmod +x $S
  rm -rf $R/$tag; timeout 900 $S $R/$tag 2>/dev/null
  sps=$(python3 -c "
import re, statistics as st
s = open('$R/$tag/run.log', errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v) // 2:]
print(round(st.median(v), 1) if v else 'none')")
  echo "G $tag agents=$a hidden=$h sps_k=$sps $(tr '\r' '\n' < $R/$tag/run.log | grep -oE 'Params +[0-9.]+[MK]' | head -1 | tr -s ' ') $(tr '\r' '\n' < $R/$tag/run.log | grep -oE 'GPU: +[0-9]+%' | tail -1 | tr -s ' ') $(tr '\r' '\n' < $R/$tag/run.log | grep -m1 -oE 'out of memory|Assertion.*' | head -1)" >> $T/AGENTS_GRID.txt
done; done; done
echo AGENTS_GRID_DONE >> $T/AGENTS_GRID.txt
