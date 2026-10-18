#!/bin/bash
# perf record of front-end events (decode.lcp, DSB misses, icache data stalls) on the current best engine; per-symbol shares
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012
D=/puffertank/docker/perf_rot; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; . $W/BEST.env
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
cp -p $X/replay_sched6 $W/replay_ferec
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
printf "PATTERN='replay_ferec 128'\nMODE='record'\nEVENTS='cpu_core/decode.lcp/u,cpu_core/frontend_retired.dsb_miss/u,cpu_core/icache_data.stalls/u'\nDURATION='25'\nDELAY='20'\n" > $D/requests/${k}_ferec.req.tmp && mv $D/requests/${k}_ferec.req.tmp $D/requests/${k}_ferec.req
env LD_LIBRARY_PATH=$N/$BEST_ENGINE/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $W/replay_ferec 128 1 4096 16384 $ACT > $W/ferec_run.log 2>&1
t=0; while [ ! -f $D/done/${k}_ferec.req ] && [ $t -lt 90 ]; do sleep 2; t=$((t+2)); done
$PERF script -i $D/results/ferec.data -F event,ip,sym,symoff,dso,period > $W/ferec.script.txt 2>/dev/null
python3 - $W/ferec.script.txt <<'PY'
import re, sys, collections
E = collections.defaultdict(collections.Counter); T = collections.Counter()
for l in open(sys.argv[1], errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(.+?)\s+\((\S+)\)\s*$', l)
    if not m: continue
    per, ev, sym = int(m.group(1)), m.group(2), re.sub(r'\+0x[0-9a-f]+$', '', m.group(3))
    E[ev][sym] += per; T[ev] += per
for ev in E:
    print(f'FEREC {ev}: top symbols')
    for s, v in E[ev].most_common(12): print(f'   {100*v/T[ev]:6.2f}%  {s[:70]}')
PY
