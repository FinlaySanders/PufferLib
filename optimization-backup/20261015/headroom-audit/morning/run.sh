#!/bin/bash
# Morning queue 2026-10-16 (user: "self wake and queue another 5-6 hours based on the results").
# Base = the v2.3f source plus the overnight winners (BASE_PATCHES, BASE_FLAGS, set at launch). Each S1 code-level item is built on
# that base in its own source copy: CG oracle build + run, PGO build, gates/corpus/8-game hash, then A/B against the base PGO
# (P-core x3, E-core x2). Items exact and positive on both cores are combined: A/B, whole box x4, counters, callgrind atlas.
M=/puffertank/experiments/nethack-headroom-20261015/morning; O=/puffertank/experiments/nethack-headroom-20261015/overnight
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
C=/puffertank/experiments/nethack-compact-state-20261008; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
LOG=$M/LOG.txt; AB=$M/AB.txt
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
SCH="SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0"
BOXENV="SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0"
BASE_PATCHES=${BASE_PATCHES:-}; BASE_FLAGS=${BASE_FLAGS:-}; EXPS=${EXPS:-elig win fo sc cm mi}
ORACLES="ONSCARY_ORACLE VCS_ORACLE SEL_ORACLE OBJCAT_TAB_MISMATCH MOVERS_ORACLE DMONSFREE_ORACLE OBJCAT_MISMATCH MT2_ELIG_MISMATCH MT2_MNUM_MISMATCH BADCOL_ORACLE MCM_ORACLE NEWSYM_MISMATCH"

mksrc() { # name patch... : base source + base patches + the given patches
  local d=$N/engines/$1; shift; rm -rf $d; mkdir -p $d; cp -a $O/src_base $d/source
  for p in $BASE_PATCHES "$@"; do python3 $p $d/source >> $M/src_$(basename $d).log 2>&1 || return 1; done
  ln -sfn $d $C/engines/lines_$(basename $d); }
cgbuild() { # name -> engines/<name>/build_cg (Release, -g, NH_MT2_CG, base flags)
  local d=$N/engines/$1; local fl="-fno-semantic-interposition -g -DNH_MT2_CG $BASE_FLAGS"
  local deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
  cmake -S $d/source -B $d/build_cg -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=$fl" "-DCMAKE_CXX_FLAGS=$fl" $deps > $d/cg_configure.log 2>&1 \
    && cmake --build $d/build_cg --target nethack -j8 > $d/cg_build.log 2>&1; }
oracle() { # name -> 0 when every oracle is silent and the 128-game hash matches
  local d=$N/engines/$1; local o=$M/oracle_$1.log
  env LD_LIBRARY_PATH=$d/build_cg $SCH taskset -c 24 $X/replay_sched6 128 1 4096 16384 $ACT > $o 2>&1
  local s=""; local bad=0; for k in $ORACLES; do c=$(grep -c $k $o); s="$s $k=$c"; [ $c -eq 0 ] || bad=1; done
  local h=$(grep -oE 'obs=[^ ]+' $o | head -1); log "ORACLE $1:$s $h"; [ $bad -eq 0 ] && [ "$h" = "obs=7a111519e889cf75" ]; }
gate() { # name -> 0 when gates 5/5, corpus 0 diffs, 8-game hash
  (cd $C && python3 check.py --quick lines_$1 > $M/gates_$1.log 2>&1); local g=$?; local p=$(grep -c '^PASS' $M/gates_$1.log)
  (cd $C && python3 check.py --hash-only lines_$1 > $M/corpus_$1.log 2>&1); local c=$(grep HASHES $M/corpus_$1.log)
  local h=$(env LD_LIBRARY_PATH=$N/engines/$1/build $SCH taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
  log "EXACT $1: gates rc=$g passes=$p corpus [$c] 8-game $h"
  [ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" && [ "$h" = "obs=948bc4a0d1ab2b7b" ]; }
pgo() { (cd $N && python3 build_pgo.py $1 $BASE_FLAGS > $M/pgo_$1.out 2>&1) && log "PGO $1 $(grep 'PGO READY' $M/pgo_$1.out | awk '{print $4}' | cut -c1-8)"; }
abrun() { # lib label core rep
  env LD_LIBRARY_PATH=$1 $SCH taskset -c $3 $X/replay_sched6 128 1 4096 16384 $ACT > $M/ab_$2_c$3_$4.log 2>&1
  echo "AB $2 cpu$3 rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/ab_$2_c$3_$4.log | tr '\n' ' ')" >> $AB; }
ab() { # name
  for r in 1 2 3; do abrun $BASELIB base_for_$1 2 $r; abrun $N/engines/$1/build $1 2 $r; done
  for r in 1 2; do abrun $BASELIB base_for_$1 16 $r; abrun $N/engines/$1/build $1 16 $r; done; log "AB $1 done"; }
gain() { # name core -> percent gain of the experiment mean over its base mean
  python3 - $AB $1 $2 <<'PY'
import re, sys, statistics as st
ab, n, c = sys.argv[1:]; b, e = [], []
for l in open(ab):
    m = re.match(r'AB (\S+) cpu(\d+) rep\d+\s+sps=([\d.]+)', l)
    if m and m.group(2) == c:
        if m.group(1) == f'base_for_{n}': b.append(float(m.group(3)))
        elif m.group(1) == n: e.append(float(m.group(3)))
print(f'{100*(st.mean(e)/st.mean(b)-1):.3f}' if b and e else 'nan')
PY
}

log "morning start: base patches [$BASE_PATCHES] flags [$BASE_FLAGS] experiments [$EXPS]"
# ---------------- base ----------------
if [ -n "$BASE_REUSE" ]; then BASELIB=$BASE_REUSE; log "base reused: $BASELIB $(sha256sum $BASELIB/libnethack.so | cut -c1-8)"
else mksrc mb_base || { log "BASE PATCH FAILED"; exit 1; }; pgo mb_base || { log "BASE BUILD FAILED"; exit 1; }
  gate mb_base || { log "BASE NOT EXACT"; exit 1; }; BASELIB=$N/engines/mb_base/build; fi
# ---------------- experiments ----------------
KEEP=""
for x in $EXPS; do
  mksrc mb_$x $M/patch_$x.py || { log "X $x PATCH FAILED"; continue; }
  cgbuild mb_$x || { log "X $x CG BUILD FAILED"; continue; }
  oracle mb_$x || { log "X $x ORACLE FAILED: no timing"; continue; }
  pgo mb_$x || { log "X $x PGO BUILD FAILED"; continue; }
  gate mb_$x || { log "X $x NOT EXACT: no timing"; continue; }
  ab mb_$x; gp=$(gain mb_$x 2); ge=$(gain mb_$x 16); log "X $x: P-core $gp% E-core $ge%"
  python3 -c "import sys; sys.exit(0 if float('$gp') > 0.15 and float('$ge') > 0 else 1)" && KEEP="$KEEP $x"
done
log "kept (exact, P > +0.15%, E > 0): [$KEEP]"
# ---------------- combination ----------------
if [ -n "$KEEP" ]; then
  P=""; for x in $KEEP; do P="$P $M/patch_$x.py"; done
  mksrc mb_all $P && cgbuild mb_all && oracle mb_all && pgo mb_all && gate mb_all && {
    ab mb_all; log "COMBINED [$KEEP]: P-core $(gain mb_all 2)% E-core $(gain mb_all 16)%"
    for r in 1 2 3 4; do for e in base all; do L=$BASELIB; [ $e = all ] && L=$N/engines/mb_all/build
      env LD_LIBRARY_PATH=$L $BOXENV $A/replay_pkA 2048 24 8192 2048 $ACT > $M/box_${e}_$r.log 2>&1
      echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/box_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done; log "box scoreboard done"
    for r in 1 2; do for lat in 0 350; do for e in base all; do L=$BASELIB; [ $e = all ] && L=$N/engines/mb_all/build
      env LD_LIBRARY_PATH=$L POOL_FWD_US=$lat $A/replay_poolA 2048 24 8192 2048 $ACT > $M/pool_${e}_${lat}_$r.log 2>&1
      echo "POOL $e lat$lat rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/pool_${e}_${lat}_$r.log | tr '\n' ' ')" >> $AB; done; done; done; log "pool harness done"
    for w in "0 512" "512 1536"; do set -- $w; for e in base all; do L=$BASELIB; [ $e = all ] && L=$N/engines/mb_all/build
      env LD_LIBRARY_PATH=$L $SCH taskset -c 2 $X/replay_sched6 128 1 $1 $2 $ACT > $M/regime_${e}_w$1.log 2>&1
      echo "REGIME $e warm$1 steps$2 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/regime_${e}_w$1.log | tr '\n' ' ')" >> $AB; done; done; log "regime check done"
    [ $(( $(date +%s) - $(cat $D/daemon_alive 2>/dev/null || echo 0) )) -lt 30 ] && { $A/hw_pair.sh mball $BASELIB $N/engines/mb_all/build 2
      log "counters mb_all: $(grep -E '^r1 (cycles|instructions|branch-misses)' $A/hw_mball.log | awk '{print $2, $NF}' | tr '\n' ' ')"; }
    rm -rf $N/engines/mb_all_g; mkdir -p $N/engines/mb_all_g; cp -a $N/engines/mb_all/source $N/engines/mb_all_g/source
    (cd $N && python3 build_pgo.py mb_all_g $BASE_FLAGS -g > $M/pgo_mb_all_g.out 2>&1) && {
      env LD_LIBRARY_PATH=$N/engines/mb_all_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
        valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file=$M/atlas_all.cg.out $A/replay_cgt 64 1 4096 512 $ACT > $M/atlas_all.log 2>&1
      callgrind_annotate --threshold=99 $M/atlas_all.cg.out > $M/atlas_all_self.txt 2>&1
      callgrind_annotate --inclusive=yes --threshold=99 $M/atlas_all.cg.out > $M/atlas_all_inclusive.txt 2>&1
      log "atlas mb_all: $(grep Collected $M/atlas_all.log | cut -c1-80)"; }
  } || log "COMBINED FAILED (see oracle/gates logs)"
fi
python3 $M/summarize.py > $M/MORNING_RESULTS.md 2>&1
log "PART1_DONE"
if [ -x $M/run_part2.sh ]; then log "part 2 start"; BASELIB=$BASELIB KEEP="$KEEP" $M/run_part2.sh; python3 $M/summarize.py > $M/MORNING_RESULTS.md 2>&1; fi
log "MORNING_DONE"
