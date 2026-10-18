#!/bin/bash
# after c6 is live-exact on 3 seeds: (1) engine A/B c6 vs landed (P x3, E x2, box 18 s x3), (2) PufferLib 5.0 trainer at 5.1M (h512)
# and 1.1M (h64) params x 2048 agents with bundled/landed/c6 engines x 2 reps, (3) our rig trainer h512/h64 x landed/c6 (live digests)
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; LOG=$W/LOG.txt
E=${1:-pk_c6}
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012; A=/puffertank/experiments/nethack-headroom-20261015
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L0=$N/fastnle_ade/build; L1=$N/$E/build
until grep -q MEASURE_GO $LOG; do sleep 30; done
echo "[$(date -u +%T)] measure start: engine $E" >> $LOG
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1; AB=$W/AB_${E}_vs_landed.txt
run() { env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $3 $X/replay_sched6 128 1 4096 16384 $ACT > $W/m_$2_c$3_$4.log 2>&1
  echo "AB $2 cpu$3 rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/m_$2_c$3_$4.log | tr '\n' ' ')" >> $AB; }
for r in 1 2 3; do run $L0 landed 2 $r; run $L1 cand 2 $r; done
for r in 1 2; do run $L0 landed 16 $r; run $L1 cand 16 $r; done
for r in 1 2 3; do for e in landed cand; do L=$L0; [ $e = cand ] && L=$L1
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 $A/replay_pkA 2048 24 8192 8192 $ACT > $W/m_box_${e}_$r.log 2>&1
  echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/m_box_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done
python3 - $AB $E >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'(AB|BOX) (\S+)(?: cpu(\d+))? rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(3), m.group(2))].append(float(m.group(4)))
out = []
for k, c, n in (('AB', '2', 'P'), ('AB', '16', 'E'), ('BOX', None, 'box 18s')):
    a, b = R.get((k, c, 'landed')), R.get((k, c, 'cand'))
    if a and b: out.append(f'{n} {st.mean(a):,.0f} -> {st.mean(b):,.0f} ({100*(st.mean(b)/st.mean(a)-1):+.1f}%)')
print('ENGINE ' + sys.argv[2] + ' vs landed: ' + ', '.join(out))
PY
# (2) PufferLib 5.0 trainer, realistic scale
P5=/puffertank/pr693; G=$T/V50C6.txt; export NETHACKDIR=$P5/vendor/fast-nle/build/dat
grun() { local tag=$1 h=$2 lib=$3; local O=$T/g6_$tag; rm -rf $O; mkdir -p $O
  ( cd $P5 && env ${lib:+LD_LIBRARY_PATH=$lib} NH_MT2=1 timeout 900 ./puffer_nethack train --headless --base.seed=73 --base.run_id=$tag --base.checkpoint_dir=$O/ckpt --base.log_dir=$O/logs \
      --policy.hidden_size=$h --vec.total_agents=2048 --vec.num_buffers=4 --train.horizon=128 --train.minibatch_size=4096 --train.total_timesteps=30000000 --base.eval_episodes=0 > $O/run.log 2>&1; echo $? > $O/rc )
  local ck=$(ls -t $O/ckpt/nethack/$tag/*.bin 2>/dev/null | head -1)
  echo "G $tag h=$h rc=$(cat $O/rc) sha=$(sha256sum "$ck" 2>/dev/null | cut -c1-16)" >> $G; }
for r in 1 2; do for h in 512 64; do grun bundled_h${h}_r$r $h ""; grun landed_h${h}_r$r $h $L0; grun cand_h${h}_r$r $h $L1; done; done
python3 - $G $E >> $LOG <<'PY'
import re, sys, collections, statistics as st
T = '/puffertank/experiments/nethack-s1-kernel-20261016/trainer'
S = collections.defaultdict(list); H = collections.defaultdict(set)
for l in open(sys.argv[1]):
    m = re.match(r'G (\S+)_h(\d+)_r\d+ h=\d+ rc=(\d+) sha=(\S*)', l)
    if not m: continue
    tag = l.split()[1]; log = open(f'{T}/g6_{tag}/run.log', errors='replace').read().replace('\r', '\n')
    v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', log)]
    v = v[len(v) // 2:] if v else []
    if v: S[(m.group(1), m.group(2))].append(st.median(v))
    H[(m.group(1), m.group(2))].add(m.group(4))
for h, n in (('512', '5.1M'), ('64', '1.1M')):
    print(f'PUFFERLIB 5.0 trainer (cand = ' + sys.argv[2] + f') {n} params, 2048 agents: ' + ', '.join(f'{e} {st.mean(S[(e, h)]):.1f}K SPS hash {sorted(H[(e, h)])}' for e in ('bundled', 'landed', 'cand') if S[(e, h)]))
PY
echo MEASURE_C6_DONE >> $LOG
