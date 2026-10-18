#!/bin/bash
# front-end counters of the current best engine (single P-core, mature window): DSB / L1i / iTLB / STLB misses, page walks, stalls
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; X=/puffertank/experiments/nethack-scheduler-20261012
D=/puffertank/docker/perf_rot; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; . $W/BEST.env
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
cp -p $X/replay_sched6 $W/replay_festat
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
EV='cpu_core/cycles/u,cpu_core/instructions/u,cpu_core/frontend_retired.dsb_miss/u,cpu_core/frontend_retired.l1i_miss/u,cpu_core/frontend_retired.itlb_miss/u,cpu_core/frontend_retired.stlb_miss/u,cpu_core/itlb_misses.walk_completed/u,cpu_core/itlb_misses.walk_active/u,cpu_core/icache_data.stalls/u,cpu_core/icache_tag.stalls/u,cpu_core/idq_uops_not_delivered.core/u,cpu_core/idq.dsb_uops/u,cpu_core/idq.mite_uops/u,cpu_core/decode.lcp/u'
printf "PATTERN='replay_festat 128'\nMODE='stat'\nEVENTS='%s'\nDURATION='30'\nDELAY='20'\n" "$EV" > $D/requests/${k}_festat.req.tmp && mv $D/requests/${k}_festat.req.tmp $D/requests/${k}_festat.req
env LD_LIBRARY_PATH=$N/$BEST_ENGINE/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $W/replay_festat 128 1 4096 16384 $ACT > $W/festat_run.log 2>&1
t=0; while [ ! -f $D/done/${k}_festat.req ] && [ $t -lt 90 ]; do sleep 2; t=$((t+2)); done
cp $D/results/festat.txt $W/festat.txt 2>/dev/null
python3 - $W/festat.txt $(grep -oE ' sps=[0-9.]+' $W/festat_run.log | tail -1 | cut -d= -f2) $BEST_ENGINE <<'PY'
import re, sys
t = open(sys.argv[1]).read(); sps = float(sys.argv[2]); steps = sps * 30
ev = {m.group(2): float(m.group(1).replace(',', '')) for m in re.finditer(r'([\d,]+)\s+cpu_core/([^/]+)/u', t)}
ins = ev.get('instructions', 1); cyc = ev.get('cycles', 1)
print(f'FESTAT {sys.argv[3]} (P-core, 30 s window, sps {sps:,.0f}): cycles/step {cyc/steps:,.0f}, instr/step {ins/steps:,.0f}, IPC {ins/cyc:.2f}')
for k in ('frontend_retired.dsb_miss', 'frontend_retired.l1i_miss', 'frontend_retired.itlb_miss', 'frontend_retired.stlb_miss', 'itlb_misses.walk_completed', 'itlb_misses.walk_active', 'icache_data.stalls', 'icache_tag.stalls', 'idq_uops_not_delivered.core', 'idq.dsb_uops', 'idq.mite_uops', 'decode.lcp'):
    if k in ev: print(f'  {k:32s} {ev[k]/steps:12,.1f}/step  {1000*ev[k]/ins:8.3f}/kinstr  {100*ev[k]/cyc:6.2f}% of cycles')
PY
