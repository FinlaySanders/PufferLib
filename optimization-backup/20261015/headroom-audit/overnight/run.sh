#!/bin/bash
# Overnight queue 2026-10-15/16 (user: "~10 hours: gather lots of information for optimisation, and try things").
# One serial queue so no timing run shares the machine. Counter jobs first (host perf server ends ~02:11 UTC).
# Every experiment is in its own source copy (engines/ov_<name>), exactness-gated before any timing, compared to the v2.3f PGO base.
O=/puffertank/experiments/nethack-headroom-20261015/overnight; A=/puffertank/experiments/nethack-headroom-20261015
N=/puffertank/experiments/nethack-engine-lines-20261014; C=/puffertank/experiments/nethack-compact-state-20261008
P=/puffertank/experiments/nethack-monster-turn-plan-20261014; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot; PERF=/usr/lib/linux-tools/7.0.0-29-generic/perf
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
LOG=$O/LOG.txt; BASE=$N/engines/mt2pgo_v23f/build; TWIN=$N/engines/mt2pgo_g/build
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
SCH="SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0"
alive() { [ $(( $(date +%s) - $(cat $D/daemon_alive 2>/dev/null || echo 0) )) -lt 30 ]; }

while ! grep -q MARCH_DONE $A/stage_march.log 2>/dev/null; do sleep 20; done
log "overnight start; base $(sha256sum $BASE/libnethack.so | cut -c1-8) twin $(sha256sum $TWIN/libnethack.so | cut -c1-8)"
rm -rf $O/src_base && cp -a $P/engines/mt2/source $O/src_base
cp -p $X/replay_sched6 $O/replay_perfo

# ---------------- A. hardware-counter atlas (needs the host perf server) ----------------
kreq() { echo $(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 )); }
rec() { # tag mode events cpu
  alive || { log "A $1 SKIPPED (perf server down)"; return; }
  local k=$(kreq)
  printf "PATTERN='replay_perfo 256'\nMODE='%s'\nEVENTS='%s'\nDURATION='45'\nDELAY='40'\n" "$2" "$3" > $D/requests/${k}_ov_$1.req.tmp && mv $D/requests/${k}_ov_$1.req.tmp $D/requests/${k}_ov_$1.req
  env LD_LIBRARY_PATH=$TWIN $SCH taskset -c $4 $O/replay_perfo 256 1 4096 16384 $ACT > $O/A_$1.run.log 2>&1
  local t=0; while [ ! -f $D/done/${k}_ov_$1.req ] && [ $t -lt 120 ]; do sleep 2; t=$((t+2)); done
  [ "$2" = record ] && $PERF script -i $D/results/ov_$1.data -F event,ip,sym,symoff,dso,period > $O/A_$1.script.txt 2>/dev/null
  [ "$2" = stat ] && cp $D/results/ov_$1.txt $O/A_$1.stat.txt 2>/dev/null
  log "A $1 ($2 on cpu $4): $(grep -oE ' sps=[0-9.]+' $O/A_$1.run.log)"; }
rec pmem   record 'mem_load_retired.l1_miss:upp,mem_load_retired.l2_miss:upp,cycles:u' 2
rec ptd3   stat   'instructions -M TopdownL3' 2
rec ptd4   stat   'instructions -M TopdownL4' 2
rec ecore  record 'cpu_atom/cycles/u,cpu_atom/br_misp_retired.all_branches/u,cpu_atom/icache.misses/u' 16
rec etd    stat   'instructions -M TopdownL1' 16
rec emem   record 'cpu_atom/mem_load_uops_retired.l1_miss/u,cpu_atom/mem_load_uops_retired.l2_miss/u,cpu_atom/cycles/u' 16

# ---------------- B. exact experiments, each in its own source copy ----------------
mkeng() { local n=$1; shift; local d=$N/engines/ov_$n; rm -rf $d; mkdir -p $d; cp -a $O/src_base $d/source
  for pch in "$@"; do python3 $O/$pch $d/source >> $O/B_$n.log 2>&1 || return 1; done; ln -sfn $d $C/engines/lines_ov_$n; }
gate() { local n=$1
  (cd $C && python3 check.py --quick lines_ov_$n > $O/B_$n.gates.log 2>&1); local g=$?; local p=$(grep -c '^PASS' $O/B_$n.gates.log)
  (cd $C && python3 check.py --hash-only lines_ov_$n > $O/B_$n.corpus.log 2>&1); local c=$(grep HASHES $O/B_$n.corpus.log)
  local h=$(env LD_LIBRARY_PATH=$N/engines/ov_$n/build $SCH taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
  log "B $n exactness: gates rc=$g passes=$p corpus [$c] 8-game $h"
  [ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" && [ "$h" = "obs=948bc4a0d1ab2b7b" ]; }
abrun() { # lib label core rep
  env LD_LIBRARY_PATH=$1 $SCH taskset -c $3 $X/replay_sched6 128 1 4096 16384 $ACT > $O/ab_$2_c$3_$4.log 2>&1
  echo "AB $2 cpu$3 rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/ab_$2_c$3_$4.log | tr '\n' ' ')" >> $O/AB.txt; }
ab() { local n=$1; for r in 1 2 3; do abrun $BASE base_for_$n 2 $r; abrun $N/engines/ov_$n/build $n 2 $r; done
  for r in 1 2; do abrun $BASE base_for_$n 16 $r; abrun $N/engines/ov_$n/build $n 16 $r; done; log "B $n A/B done"; }
expt() { local n=$1 f=$2; shift 2
  mkeng $n "$@" || { log "B $n PATCH FAILED"; return; }
  (cd $N && python3 build_pgo.py ov_$n $f > $O/B_$n.build.out 2>&1) || { log "B $n BUILD FAILED"; return; }
  log "B $n built [$f] $(grep 'PGO READY' $O/B_$n.build.out | cut -c1-40)"
  gate $n || { log "B $n NOT EXACT: no timing"; return; }
  ab $n; }
HARD="-fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
expt e1     ""                                patch_e1.py
expt v3hard "-march=x86-64-v3 $HARD"
expt e6     ""                                patch_e6.py
expt native "-march=native"
expt hard   "$HARD"
expt v3e1e6 "-march=x86-64-v3 $HARD"         patch_e1.py patch_e6.py

# packer PA+PC (harness header) clean A/B on the base engine
for r in 1 2 3; do for v in A C; do env LD_LIBRARY_PATH=$BASE $SCH taskset -c 2 $A/replay_pk$v 128 1 4096 16384 $ACT > $O/pk_${v}_${r}.log 2>&1
  echo "PK $v rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/pk_${v}_${r}.log | tr '\n' ' ')" >> $O/AB.txt; done; done; log "packer A/B done"

# ---------------- C. information without counters ----------------
# C1 callgrind atlas of the base (debug twin): instructions, simulated cache and branch behaviour, call graph
env LD_LIBRARY_PATH=$TWIN SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
  valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --cache-sim=yes --branch-sim=yes --callgrind-out-file=$O/C1_atlas.cg.out \
  $A/replay_cgt 64 1 4096 512 $ACT > $O/C1_atlas.log 2>&1
callgrind_annotate --inclusive=yes --threshold=99.9 $O/C1_atlas.cg.out > $O/C1_atlas_inclusive.txt 2>&1
callgrind_annotate --threshold=99.9 $O/C1_atlas.cg.out > $O/C1_atlas_self.txt 2>&1
log "C1 atlas done: $(grep Collected $O/C1_atlas.log | cut -c1-120)"
# C2 game-age regimes: the same callgrind on four windows
for w in "0 512" "512 1536" "2048 2048" "8192 512"; do set -- $w
  env LD_LIBRARY_PATH=$TWIN SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$2 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
    valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file=$O/C2_w$1.cg.out $A/replay_cgt 64 1 $1 $2 $ACT > $O/C2_w$1.log 2>&1
  callgrind_annotate --inclusive=yes --threshold=99 $O/C2_w$1.cg.out > $O/C2_w$1_inclusive.txt 2>&1
  callgrind_annotate --threshold=99 $O/C2_w$1.cg.out > $O/C2_w$1_self.txt 2>&1; log "C2 window warm $1 steps $2 done"; done
# C3 rotation sweep (games stepped in rotation per core): SPS by active-set size, base engine, P-core
for a in 1 2 4 8 16 32 64; do env LD_LIBRARY_PATH=$BASE SCHED_C=1 SCHED_A=$a SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
  $X/replay_sched6 128 1 4096 16384 $ACT > $O/C3_a$a.log 2>&1; echo "ROT A=$a $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/C3_a$a.log | tr '\n' ' ')" >> $O/AB.txt; done; log "C3 rotation sweep done"
# C4 whole-box scaling by core set (hybrid harness, zero latency), base and v3hard
for e in base v3hard; do L=$BASE; [ $e = v3hard ] && L=$N/engines/ov_v3hard/build; [ -f $L/libnethack.so ] || continue
  for cfg in "8 0,2,4,6,8,10,12,14" "16 16-31" "24 -" "32 -"; do set -- $cfg; TS=""; [ "$2" != "-" ] && TS="taskset -c $2"
    env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 \
      $TS $A/replay_pkA 2048 $1 8192 2048 $ACT > $O/C4_${e}_w$1.log 2>&1
    echo "SCALE $e W$1 cores[$2] $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/C4_${e}_w$1.log | tr '\n' ' ')" >> $O/AB.txt; done; done; log "C4 scaling done"
# C5 S1a boundary trace (per fast move decisions, 8 games) for the offline kernel bench
env LD_LIBRARY_PATH=$P/engines/mt2/build_trace NH_MT2_TRACE=$O/C5_s1a_trace.txt NH_MT2_TRACE_ENV=0 SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 \
  taskset -c 2 $X/replay_sched6 8 1 4096 512 $ACT > $O/C5_trace.log 2>&1; gzip -f $O/C5_s1a_trace.txt; log "C5 trace: $(ls -la $O/C5_s1a_trace.txt.gz | awk '{print $5}') bytes"
# C6 census (CG build): why monsters miss the fast path, species, vision causes
env LD_LIBRARY_PATH=$P/engines/mt2/build_cg NH_MT2_STATS=$O/C6_census.txt NH_VIS_VERIFY=0 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 \
  taskset -c 2 $X/replay_sched6 128 1 4096 16384 $ACT > $O/C6_census.log 2>&1; log "C6 census done"

# ---------------- D. whole-box scoreboard: 4 reps each, zero latency ----------------
for r in 1 2 3 4; do for e in base x3 v3hard v3e1e6; do
  case $e in base) L=$BASE;; x3) L=$N/engines/mt2pgo_x3/build;; *) L=$N/engines/ov_$e/build;; esac; [ -f $L/libnethack.so ] || continue
  env LD_LIBRARY_PATH=$L SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 \
    $A/replay_pkA 2048 24 8192 2048 $ACT > $O/D_${e}_$r.log 2>&1
  echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/D_${e}_$r.log | tr '\n' ' ')" >> $O/AB.txt; done; done; log "D scoreboard done"

python3 $O/summarize.py > $O/OVERNIGHT_RESULTS.md 2>&1
log "OVERNIGHT_DONE"
