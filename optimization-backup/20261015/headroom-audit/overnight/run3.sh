#!/bin/bash
# counter explanations for every overnight experiment (perf server restarted 23:34, alive to ~11:34 UTC): 2-rep stat pairs vs the base
O=/puffertank/experiments/nethack-headroom-20261015/overnight; A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
BASE=$N/engines/mt2pgo_v23f/build; D=/puffertank/docker/perf_rot
log() { echo "[$(date -u +%T)] $*" >> $O/LOG.txt; }
while ! grep -q APPENDIX_DONE $O/LOG.txt 2>/dev/null; do sleep 30; done
for n in e1 e6 hard v3hard native v3e1e6 x3; do
  L=$N/engines/ov_$n/build; [ $n = x3 ] && L=$N/engines/mt2pgo_x3/build
  [ -f $L/libnethack.so ] || { log "F $n: no build, counters skipped"; continue; }
  [ $(( $(date +%s) - $(cat $D/daemon_alive) )) -lt 30 ] || { log "F perf server down: counters stop at $n"; break; }
  $A/hw_pair.sh ov$n $BASE $L 2; log "F counters $n: $(grep -E '^r1 (cycles|instructions|branch-misses)' $A/hw_ov$n.log | awk '{print $2, $NF}' | tr '\n' ' ')"
done
{ echo; echo "## Hardware counters per agent step (P-core, 2 pairs each; base = v2.3f PGO)"; for n in e1 e6 hard v3hard native v3e1e6 x3; do
  [ -f $A/hw_ov$n.log ] && { echo; echo "### $n"; echo '```'; grep -E '^r[12] ' $A/hw_ov$n.log; echo '```'; }; done; } >> $O/OVERNIGHT_RESULTS.md
log "COUNTERS_DONE"
