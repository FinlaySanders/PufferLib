#!/bin/bash
# counter A/B: hw_pair.sh TAG LIBDIR_A LIBDIR_B [reps]; one stat request per 256-game run, attached after warm-up; per-step table at the end
A=/puffertank/experiments/nethack-headroom-20261015; X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
T=$1; LA=$2; LB=$3; REPS=${4:-2}; L=$A/hw_$T.log; : > $L
EV='cycles,instructions,branch-misses,L1-dcache-load-misses,mem_load_retired.l2_miss,frontend_retired.dsb_miss,frontend_retired.l1i_miss'
cp -p $X/replay_sched6 $A/replay_p${T}a; cp -p $X/replay_sched6 $A/replay_p${T}b
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
for rep in $(seq 1 $REPS); do for v in a:$LA b:$LB; do n=${v%%:*}; lib=${v#*:}; tag=${T}${n}_r$rep
  printf "PATTERN='replay_p%s%s 256'\nMODE='stat'\nEVENTS='%s'\nDURATION='45'\nDELAY='34'\n" $T $n "$EV" > $D/requests/${k}_$tag.req.tmp && mv $D/requests/${k}_$tag.req.tmp $D/requests/${k}_$tag.req; k=$((k+1))
  env LD_LIBRARY_PATH=$lib SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $A/replay_p$T$n 256 1 4096 16384 $ACT > $A/hw_$tag.log 2>&1
  t=0; while [ ! -f $D/results/$tag.txt ] && [ $t -lt 60 ]; do sleep 2; t=$((t+2)); done
  echo "$tag $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $A/hw_$tag.log | tr '\n' ' ')" >> $L; done; done
python3 - $T $REPS >> $L <<'PY'
import re, sys
T, REPS = sys.argv[1], int(sys.argv[2]); R = '/puffertank/docker/perf_rot/results'
sps = {}
for l in open(f'/puffertank/experiments/nethack-headroom-20261015/hw_{T}.log'):
    m = re.match(rf'({T}[ab]_r\d+)\s+sps=([\d.]+)', l)
    if m: sps[m.group(1)] = float(m.group(2))
def load(f):
    d = {}
    for l in open(f):
        m = re.match(r'\s*([\d,]+)\s+cpu_core/([\w.\-]+)/', l)
        if m: d[m.group(2)] = int(m.group(1).replace(',', ''))
    return d
for r in range(1, REPS + 1):
    a, b = load(f'{R}/{T}a_r{r}.txt'), load(f'{R}/{T}b_r{r}.txt')
    for k in a:
        if k in b and a[k]:
            pa = a[k] / (sps[f'{T}a_r{r}'] * 45); pb = b[k] / (sps[f'{T}b_r{r}'] * 45)
            print(f'r{r} {k:28s} {pa:10.1f} -> {pb:10.1f} per step {100*(pb/pa-1):+6.2f}%')
PY
echo HW_PAIR_DONE >> $L
