#!/bin/bash
# PGO workload experiment (2026-10-16 07:00): the profiled build size-optimises benchmark-hot code (mcalcmove: div/idiv where the
# plain -O3 build multiplies). Same source (mb_all = v2.4a), three profile choices, each A/B'd against mb_all (old profile):
#   mix   = old score+depth replays + 64 benchmark-corpus games the benchmark never plays (slots 32-47, steps 0-16384)
#   bench = those 64 games only
#   hot   = old profile, --param=hot-bb-count-ws-permille=999 (more blocks treated as hot)
W=/puffertank/experiments/nethack-headroom-20261015/pgow; N=/puffertank/experiments/nethack-engine-lines-20261014
C=/puffertank/experiments/nethack-compact-state-20261008; X=/puffertank/experiments/nethack-scheduler-20261012
A=/puffertank/experiments/nethack-headroom-20261015; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
LOG=$W/LOG2.txt; AB=$W/AB2.txt; BASE=$N/engines/pw_hot/build
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
SCH="SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0"
BOXENV="SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0"
log() { echo "[$(date -u +%T)] $*" >> $LOG; }
run() { # lib label core warm steps seg rep
  env LD_LIBRARY_PATH=$1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$6 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $3 $X/replay_sched6 128 1 $4 $5 $ACT > $W/r_$2_c$3_w$4_$7.log 2>&1
  echo "AB $2 cpu$3 warm$4 rep$7 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/r_$2_c$3_w$4_$7.log | tr '\n' ' ')" >> $AB; }
log "pgo flags round 2 start; base pw_hot (999) $(sha256sum $BASE/libnethack.so | cut -c1-8)"
for v in h1000 h999pt; do
  d=$N/engines/pw_$v; rm -rf $d; mkdir -p $d; cp -a $N/engines/mb_all/source $d/source; ln -sfn $d $C/engines/lines_pw_$v
  wl=old; extra="--param=hot-bb-count-ws-permille=999 -fprofile-partial-training"; [ $v = h1000 ] && extra="--param=hot-bb-count-ws-permille=1000"
  (cd $N && PW_WORKLOAD=$wl python3 build_pgo_pw.py pw_$v $FL $extra > $W/build_$v.out 2>&1) || { log "$v BUILD FAILED"; continue; }
  log "$v built $(grep 'PGO READY' $W/build_$v.out | awk '{print $4}' | cut -c1-8)"
  (cd $C && python3 check.py --quick lines_pw_$v > $W/gates_$v.log 2>&1); g=$?; p=$(grep -c '^PASS' $W/gates_$v.log)
  (cd $C && python3 check.py --hash-only lines_pw_$v > $W/corpus_$v.log 2>&1); c=$(grep HASHES $W/corpus_$v.log)
  log "$v exactness: gates rc=$g passes=$p corpus [$c]"
  [ $g -eq 0 ] && [ "$p" = 5 ] && echo "$c" | grep -q " 0$" || { log "$v NOT EXACT"; continue; }
  for r in 1 2 3; do run $BASE base_$v 2 4096 16384 16384 $r; run $d/build $v 2 4096 16384 16384 $r; done
  for r in 1 2; do run $BASE base_$v 16 4096 16384 16384 $r; run $d/build $v 16 4096 16384 16384 $r; done
  for r in 1 2; do for w in "0 512" "512 1536"; do set -- $w; run $BASE base_$v 2 $1 $2 512 $r; run $d/build $v 2 $1 $2 512 $r; done; done
  for r in 1 2; do for e in base_$v $v; do L=$BASE; [ $e = $v ] && L=$d/build
    env LD_LIBRARY_PATH=$L $BOXENV $A/replay_pkA 2048 24 8192 2048 $ACT > $W/box_${e}_$r.log 2>&1
    echo "BOX $e rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $W/box_${e}_$r.log | tr '\n' ' ')" >> $AB; done; done
  log "$v measured"
done
python3 - $AB >> $LOG <<'PY'
import re, sys, collections, statistics as st
R = collections.defaultdict(list)
for l in open(sys.argv[1]):
    m = re.match(r'(AB|BOX) (\S+)(?: cpu(\d+) warm(\d+))? rep\d+\s+sps=([\d.]+)', l)
    if m: R[(m.group(1), m.group(2), m.group(3), m.group(4))].append(float(m.group(5)))
for v in ('h1000', 'h999pt'):
    out = []
    for kind, c, w, name in (('AB', '2', '4096', 'P mature'), ('AB', '16', '4096', 'E mature'), ('AB', '2', '0', 'P steps 0-512'), ('AB', '2', '512', 'P steps 512-2048'), ('BOX', None, None, 'box')):
        b, e = R.get((kind, f'base_{v}', c, w)), R.get((kind, v, c, w))
        if b and e: out.append(f'{name} {100*(st.mean(e)/st.mean(b)-1):+.2f}%')
    print(f'SUMMARY {v}: ' + ', '.join(out))
PY
log "PGOW2_DONE"
