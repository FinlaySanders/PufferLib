#!/bin/bash
# k4 port on v2.4a: CG oracle build+run, PGO (session flags), gates/corpus/hash, A/B vs pw_h999pt (P x3, E x2), early windows, box x2
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014
C=/puffertank/experiments/nethack-compact-state-20261008; X=/puffertank/experiments/nethack-scheduler-20261012
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
LOG=$W/LOG.txt; AB=$W/AB_${1:-k4}.txt; BASE=${BASELIB:-$N/engines/pw_h999pt/build}
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training"
CGFL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
ORACLES="BT_ORACLE BL_ORACLE UF_ORACLE OBJCOL_ORACLE VCS2_ORACLE XT_ORACLE K4_ORACLE SEARCH_ORACLE ONSCARY_ORACLE VCS_ORACLE SEL_ORACLE OBJCAT_TAB_MISMATCH MOVERS_ORACLE DMONSFREE_ORACLE OBJCAT_MISMATCH MT2_ELIG_MISMATCH MT2_MNUM_MISMATCH BADCOL_ORACLE MCM_ORACLE MB_ORACLE SL_ORACLE DW_ORACLE"
BOXENV="SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0"
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
run() { env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$6 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $3 $X/replay_sched6 128 1 $4 $5 $ACT > $W/r_$2_c$3_w$4_$7.log 2>&1
  echo "AB $2 cpu$3 warm$4 rep$7 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/r_$2_c$3_w$4_$7.log | tr '\n' ' ')" >> $AB; }
v=${1:-k4}; d=$N/engines/pk_$v
log "port $v start"
rm -rf $d; mkdir -p $d; cp -a $SRC $d/source; for p in ${PATCHES:-$W/patch_k4.py}; do python3 $p $d/source >> $W/src_$v.log 2>&1 || { log "PATCH FAILED $p"; exit 1; }; done
ln -sfn $d $C/engines/lines_pk_$v
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
cmake -S $d/source -B $d/build_cg -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" "-DCMAKE_CXX_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" $deps > $d/cg_configure.log 2>&1 \
  && cmake --build $d/build_cg --target nethack -j16 > $d/cg_build.log 2>&1 || { log "CG BUILD FAILED"; exit 1; }
o=$W/oracle_$v.log
env LD_LIBRARY_PATH=$d/build_cg SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 24 $X/replay_sched6 128 1 4096 16384 $ACT > $o 2>&1
s=""; bad=0; for k in $ORACLES; do c=$(grep -c $k $o); s="$s $k=$c"; [ $c -eq 0 ] || bad=1; done; h=$(grep -oE 'obs=[^ ]+' $o | head -1)
log "ORACLE:$s $h"; [ $bad -eq 0 ] && [ "$h" = "obs=7a111519e889cf75" ] || { log "ORACLE FAILED"; exit 1; }
(cd $N && python3 build_pgo.py pk_$v $FL > $W/pgo_$v.out 2>&1) || { log "PGO BUILD FAILED"; exit 1; }
log "PGO $(grep 'PGO READY' $W/pgo_$v.out | awk '{print $4}' | cut -c1-8)"
(cd $C && python3 check.py --quick lines_pk_$v > $W/gates_$v.log 2>&1); g=$?; p=$(grep -c '^PASS' $W/gates_$v.log)
(cd $C && python3 check.py --hash-only lines_pk_$v > $W/corpus_$v.log 2>&1); c=$(grep HASHES $W/corpus_$v.log)
h=$(env LD_LIBRARY_PATH=$d/build SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
log "EXACT: gates rc=$g passes=$p corpus [$c] 8-game $h"
[ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" && [ "$h" = "obs=948bc4a0d1ab2b7b" ] || { log "NOT EXACT"; exit 1; }
while [ -e $W/CENSUS_RUNNING ]; do sleep 5; done
# live gate: 3 trainer seeds x 150 epochs of live learning, per-epoch obs hashes equal to landed's (cached references)
python3 - $v $d/build > $W/live_$v.json <<'PY2'
import json, sys, copy
P = '/puffertank/experiments/nethack-monster-turn-plan-20261014'
base = [a for a in json.load(open(f'{P}/ab_mt2v19.json')) if a['label'] == 'mt2v19_live_on_v22'][0]
jobs = []
for seed in (901, 902, 903):
    a = copy.deepcopy(base); a['label'] = f'lg{seed}_{sys.argv[1]}'; a['env']['LD_LIBRARY_PATH'] = sys.argv[2]
    if seed != 901: a['args'] = a['args'] + [f'--extra=--base.seed={seed}']
    jobs.append(a)
print(json.dumps(jobs, indent=1))
PY2
for s in 901 902 903; do rm -rf /puffertank/experiments/nethack-24h-20261009/runs/lg${s}_$v; done
(cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $W/live_$v.json > $W/live_$v.log 2>&1)
lv=$(python3 - $v <<'PY2'
import re, sys
def ep(t):
    try: s = open(f'/puffertank/experiments/nethack-24h-20261009/runs/{t}/run.log', errors='replace').read()
    except OSError: return {}
    return {int(m.group(1)): m.group(2) for m in re.finditer(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)}
bad = 0; out = []
for seed, ref in ((901, 'tb_landed_w512_r1'), (902, 'ls902_landed'), (903, 'ls903_landed')):
    a, b = ep(ref), ep(f'lg{seed}_{sys.argv[1]}'); d = [k for k in sorted(a) if b.get(k) != a[k]]
    bad |= bool(d) or len(b) != 150; out.append(f'{seed}:{d[0] if d else "ok"}/{len(b)}')
print(('LIVE_OK ' if not bad else 'LIVE_FAIL ') + ' '.join(out))
PY2
)
log "LIVE GATE: $lv"; echo "$lv" | grep -q LIVE_OK || { log "NOT LIVE-EXACT"; exit 1; }
[ -n "$WAIT_FOR" ] && { log "timing waits for $WAIT_FOR"; while ! grep -qs PROFILE_DONE $WAIT_FOR; do sleep 5; done; }
for r in 1 2 3; do run $BASE base 2 4096 16384 16384 $r; run $d/build $v 2 4096 16384 16384 $r; done
for r in 1 2; do run $BASE base 16 4096 16384 16384 $r; run $d/build $v 16 4096 16384 16384 $r; done
[ -n "$QUICK" ] || for r in 1 2; do for w in "0 512" "512 1536"; do set -- $w; run $BASE base 2 $1 $2 512 $r; run $d/build $v 2 $1 $2 512 $r; done; done
[ -n "$QUICK" ] || for r in 1 2 3; do for e in base $v; do L=$BASE; [ $e = $v ] && L=$d/build
  env LD_LIBRARY_PATH=$L $BOXENV $A/replay_pkA 2048 24 8192 8192 $ACT > $W/box_${e}_$r.log 2>&1
  echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/box_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done
python3 - $AB $v >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list); v = sys.argv[2]
for l in open(sys.argv[1]):
    m = re.match(r'(AB|BOX) (\S+)(?: cpu(\d+) warm(\d+))? rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2), m.group(3), m.group(4))].append(float(m.group(5)))
out = []
for kind, c, w, name in (('AB', '2', '4096', 'P mature'), ('AB', '16', '4096', 'E mature'), ('AB', '2', '0', 'P steps 0-512'), ('AB', '2', '512', 'P steps 512-2048'), ('BOX', None, None, 'box')):
    b, e = R.get((kind, 'base', c, w)), R.get((kind, v, c, w))
    if b and e: out.append(f'{name} {st.mean(b):,.0f} -> {st.mean(e):,.0f} {100*(st.mean(e)/st.mean(b)-1):+.2f}%')
print('SUMMARY ' + v + ': ' + ', '.join(out))
PY
log "PORT_DONE $v"
