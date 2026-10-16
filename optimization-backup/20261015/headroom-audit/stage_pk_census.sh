#!/bin/bash
# packer census: precise branch + cycle samples on the harness built with the current packer header (headers_p), engine = v2.3a twin
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf; L=$A/stage_pk_census.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
echo "pk census start $(date -u +%T)" > $L
k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
printf "PATTERN='replay_pkcen 256'\nMODE='record'\nEVENTS='br_misp_retired.all_branches:upp,br_inst_retired.cond:upp,cycles:u'\nDURATION='45'\nDELAY='34'\n" > $D/requests/${k}_pk_br.req.tmp && mv $D/requests/${k}_pk_br.req.tmp $D/requests/${k}_pk_br.req
env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $A/replay_pkcen 256 1 4096 16384 $ACT > $A/pk_br.run.log 2>&1
t=0; while [ ! -f $D/done/${k}_pk_br.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
$PERF script -i $D/results/pk_br.data -F event,ip,sym,symoff,dso,period > $A/pk_br.script.txt 2>/dev/null
echo "pk_br: $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $A/pk_br.run.log | tr '\n' ' ') samples $(wc -l < $A/pk_br.script.txt) $(date -u +%T)" >> $L
echo PK_CENSUS_DONE >> $L
