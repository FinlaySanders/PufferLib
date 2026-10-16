#!/bin/bash
# Morning queue part 2 (called by run.sh after part 1): per-turn items on top of the part-1 combination (mb_all) when it passed,
# else on the morning base. Items: ds (search precheck), to (timeout scan), md (monster timers), mm (movemon Conflict cache).
M=/puffertank/experiments/nethack-headroom-20261015/morning; O=/puffertank/experiments/nethack-headroom-20261015/overnight
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
C=/puffertank/experiments/nethack-compact-state-20261008; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; D=/puffertank/docker/perf_rot
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
LOG=$M/LOG.txt; AB=$M/AB.txt
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
SCH="SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0"
BOXENV="SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0"
EXPS2=${EXPS2:-ds to md mm}
ORACLES="SEARCH_ORACLE ONSCARY_ORACLE VCS_ORACLE SEL_ORACLE OBJCAT_TAB_MISMATCH MOVERS_ORACLE DMONSFREE_ORACLE OBJCAT_MISMATCH MT2_ELIG_MISMATCH MT2_MNUM_MISMATCH BADCOL_ORACLE MCM_ORACLE NEWSYM_MISMATCH"
P1=""; for x in $KEEP; do P1="$P1 $M/patch_$x.py"; done
if [ -n "$KEEP" ] && grep -q "COMBINED \[" $LOG && [ -f $N/engines/mb_all/build/libnethack.so ]; then BASE2=$N/engines/mb_all/build; B2P="$BASE_PATCHES $P1"; B2N=mb_all
else BASE2=$BASELIB; B2P="$BASE_PATCHES"; B2N=base; fi
log "part 2: base $B2N ($(sha256sum $BASE2/libnethack.so | cut -c1-8)), patches [$B2P], items [$EXPS2]"

mksrc() { local d=$N/engines/$1; shift; rm -rf $d; mkdir -p $d; cp -a $O/src_base $d/source
  for p in $B2P "$@"; do python3 $p $d/source >> $M/src_$(basename $d).log 2>&1 || return 1; done
  ln -sfn $d $C/engines/lines_$(basename $d); }
cgbuild() { local d=$N/engines/$1; local fl="-fno-semantic-interposition -g -DNH_MT2_CG $BASE_FLAGS"
  local deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
  cmake -S $d/source -B $d/build_cg -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=$fl" "-DCMAKE_CXX_FLAGS=$fl" $deps > $d/cg_configure.log 2>&1 \
    && cmake --build $d/build_cg --target nethack -j8 > $d/cg_build.log 2>&1; }
oracle() { local d=$N/engines/$1; local o=$M/oracle_$1.log
  env LD_LIBRARY_PATH=$d/build_cg $SCH taskset -c 24 $X/replay_sched6 128 1 4096 16384 $ACT > $o 2>&1
  local s=""; local bad=0; for k in $ORACLES; do c=$(grep -c $k $o); s="$s $k=$c"; [ $c -eq 0 ] || bad=1; done
  local h=$(grep -oE 'obs=[^ ]+' $o | head -1); log "ORACLE $1:$s $h"; [ $bad -eq 0 ] && [ "$h" = "obs=7a111519e889cf75" ]; }
gate() { (cd $C && python3 check.py --quick lines_$1 > $M/gates_$1.log 2>&1); local g=$?; local p=$(grep -c '^PASS' $M/gates_$1.log)
  (cd $C && python3 check.py --hash-only lines_$1 > $M/corpus_$1.log 2>&1); local c=$(grep HASHES $M/corpus_$1.log)
  local h=$(env LD_LIBRARY_PATH=$N/engines/$1/build $SCH taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
  log "EXACT $1: gates rc=$g passes=$p corpus [$c] 8-game $h"
  [ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" && [ "$h" = "obs=948bc4a0d1ab2b7b" ]; }
pgo() { (cd $N && python3 build_pgo.py $1 $BASE_FLAGS > $M/pgo_$1.out 2>&1) && log "PGO $1 $(grep 'PGO READY' $M/pgo_$1.out | awk '{print $4}' | cut -c1-8)"; }
abrun() { env LD_LIBRARY_PATH=$1 $SCH taskset -c $3 $X/replay_sched6 128 1 4096 16384 $ACT > $M/ab_$2_c$3_$4.log 2>&1
  echo "AB $2 cpu$3 rep$4 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/ab_$2_c$3_$4.log | tr '\n' ' ')" >> $AB; }
ab() { for r in 1 2 3; do abrun $BASE2 base_for_$1 2 $r; abrun $N/engines/$1/build $1 2 $r; done
  for r in 1 2; do abrun $BASE2 base_for_$1 16 $r; abrun $N/engines/$1/build $1 16 $r; done; log "AB $1 done"; }
gain() { python3 - $AB $1 $2 <<'PY'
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

KEEP2=""
for x in $EXPS2; do
  mksrc mb2_$x $M/patch_$x.py || { log "X2 $x PATCH FAILED"; continue; }
  cgbuild mb2_$x || { log "X2 $x CG BUILD FAILED"; continue; }
  oracle mb2_$x || { log "X2 $x ORACLE FAILED: no timing"; continue; }
  pgo mb2_$x || { log "X2 $x PGO BUILD FAILED"; continue; }
  gate mb2_$x || { log "X2 $x NOT EXACT: no timing"; continue; }
  ab mb2_$x; gp=$(gain mb2_$x 2); ge=$(gain mb2_$x 16); log "X2 $x: P-core $gp% E-core $ge%"
  python3 -c "import sys; sys.exit(0 if float('$gp') > 0.15 and float('$ge') > 0 else 1)" && KEEP2="$KEEP2 $x"
done
log "part 2 kept (exact, P > +0.15%, E > 0): [$KEEP2]"
FINAL=$BASE2; FN=$B2N
if [ -n "$KEEP2" ]; then
  P2=""; for x in $KEEP2; do P2="$P2 $M/patch_$x.py"; done
  mksrc mb_all2 $P2 && cgbuild mb_all2 && oracle mb_all2 && pgo mb_all2 && gate mb_all2 && {
    ab mb_all2; log "COMBINED2 [$KEEP2] vs $B2N: P-core $(gain mb_all2 2)% E-core $(gain mb_all2 16)%"; FINAL=$N/engines/mb_all2/build; FN=all2; } \
    || log "COMBINED2 FAILED"
fi
# morning scoreboard: the morning base vs the final engine of the morning (P/E A/B, whole box, pool, early windows, counters)
if [ "$FINAL" != "$BASELIB" ]; then
  for r in 1 2 3; do abrun $BASELIB morning_base 2 $r; abrun $FINAL morning_final 2 $r; done
  for r in 1 2; do abrun $BASELIB morning_base 16 $r; abrun $FINAL morning_final 16 $r; done
  log "MORNING final ($FN) vs base: P-core $(python3 - $AB <<'PY'
import re, sys, statistics as st
b = [float(m.group(1)) for l in open(sys.argv[1]) for m in [re.match(r'AB morning_base cpu2 rep\d+\s+sps=([\d.]+)', l)] if m]
e = [float(m.group(1)) for l in open(sys.argv[1]) for m in [re.match(r'AB morning_final cpu2 rep\d+\s+sps=([\d.]+)', l)] if m]
print(f'{100*(st.mean(e)/st.mean(b)-1):+.2f}%')
PY
)"
  for r in 1 2 3 4; do for e in base final; do L=$BASELIB; [ $e = final ] && L=$FINAL
    env LD_LIBRARY_PATH=$L $BOXENV $A/replay_pkA 2048 24 8192 2048 $ACT > $M/box2_${e}_$r.log 2>&1
    echo "BOX2 $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/box2_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done; log "box scoreboard (morning base vs final) done"
  for w in "0 512" "512 1536"; do set -- $w; for e in base final; do L=$BASELIB; [ $e = final ] && L=$FINAL
    env LD_LIBRARY_PATH=$L $SCH taskset -c 2 $X/replay_sched6 128 1 $1 $2 $ACT > $M/regime2_${e}_w$1.log 2>&1
    echo "REGIME2 $e warm$1 steps$2 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $M/regime2_${e}_w$1.log | tr '\n' ' ')" >> $AB; done; done; log "regime check (morning base vs final) done"
  [ $(( $(date +%s) - $(cat $D/daemon_alive 2>/dev/null || echo 0) )) -lt 30 ] && { $A/hw_pair.sh mfinal $BASELIB $FINAL 2
    log "counters final vs morning base: $(grep -E '^r1 (cycles|instructions|branch-misses)' $A/hw_mfinal.log | awk '{print $2, $NF}' | tr '\n' ' ')"; }
fi
log "part 2 done"
