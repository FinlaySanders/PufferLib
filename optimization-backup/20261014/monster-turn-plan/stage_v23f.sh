#!/bin/bash
# vision item 2 (v2.3f: branch-free Bresenham steps in the clear-path macros): build, gates, CG oracle, plain A/B, corpus, PGO build + A/B vs v2.3e
P=/puffertank/experiments/nethack-monster-turn-plan-20261014; E=$P/engines/mt2; N=/puffertank/experiments/nethack-engine-lines-20261014
X=/puffertank/experiments/nethack-scheduler-20261012; C=/puffertank/experiments/nethack-compact-state-20261008; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$P/stage_v23f.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0
while ! grep -q STAGEV23E_DONE $P/stage_v23e.log; do sleep 10; done
grep -q "PGO v2.3e rep3" $P/stage_v23e.log && grep -q STAGEV23E_DONE $P/stage_v23e.log || { echo "v2.3e stage incomplete, not starting" > $L; exit 1; }
echo "stage v2.3f start $(date -u +%T)" > $L
stop() { echo "$1" >> $L; echo "STAGEV23F_DONE $(date -u +%T)" >> $L; exit 1; }
mkdir -p $N/engines/mt2pgo_v23e/build && cp -p $N/engines/mt2pgo/build/libnethack.so $N/engines/mt2pgo_v23e/build/libnethack.so
echo "saved v2.3e PGO $(sha256sum $N/engines/mt2pgo_v23e/build/libnethack.so | cut -c1-8)" >> $L
grep -q "v2.3f" $E/source/src/vision.c || { cd $P && python3 apply_mt2_v23f.py >> $L 2>&1 || stop "APPLY FAILED"; }
for b in build build_trace build_cg; do cmake --build $E/$b --target nethack -j8 > $E/${b}_v23f.log 2>&1; echo "$b rc=$? errors=$(grep -c ' error' $E/${b}_v23f.log)" >> $L; done
grep -q "^build rc=0 errors=0" $L || stop "BUILD FAILED"
grep -q "^build_cg rc=0 errors=0" $L || stop "CG BUILD FAILED"
mkdir -p $E/build_v23f && cp -p $E/build/libnethack.so $E/build_v23f/libnethack.so
H=$(env LD_LIBRARY_PATH=$E/build_v23f NH_MT2=1 SCHED_C=1 SCHED_A=8 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 8 1 4096 16384 $ACT 2>&1 | grep -oE 'obs=[^ ]+')
echo "8-game hash $H (want obs=948bc4a0d1ab2b7b) $(date -u +%T)" >> $L; [ "$H" = "obs=948bc4a0d1ab2b7b" ] || stop "8-GAME HASH MISMATCH"
cd $C && python3 check.py --quick lines_mt2 > $P/v23f_gates.log 2>&1; echo "quick gates rc=$? passes=$(grep -c '^PASS' $P/v23f_gates.log) $(date -u +%T)" >> $L
grep -q "quick gates rc=0 passes=5" $L || stop "QUICK GATES FAILED"
env LD_LIBRARY_PATH=$E/build_cg NH_MT2=1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 24 $X/replay_sched6 128 1 4096 16384 $ACT > $P/v23f_cg_oracle.log 2>&1
echo "CG oracle: VCS $(grep -c VCS_ORACLE $P/v23f_cg_oracle.log) [$(grep -m1 "VCS hits" $P/v23f_cg_oracle.log)] SEL $(grep -c SEL_ORACLE $P/v23f_cg_oracle.log) TAB $(grep -c OBJCAT_TAB_MISMATCH $P/v23f_cg_oracle.log) MOVERS_ORACLE $(grep -c MOVERS_ORACLE $P/v23f_cg_oracle.log) DMONSFREE_ORACLE $(grep -c DMONSFREE_ORACLE $P/v23f_cg_oracle.log) OBJCAT_MISMATCH $(grep -c OBJCAT_MISMATCH $P/v23f_cg_oracle.log) $(grep -oE 'obs=[^ ]+' $P/v23f_cg_oracle.log) $(date -u +%T)" >> $L
grep -q "VCS 0 \[.*\] SEL 0 TAB 0 MOVERS_ORACLE 0 DMONSFREE_ORACLE 0 OBJCAT_MISMATCH 0 obs=7a111519e889cf75" $L || stop "ORACLE FAILED"
run() { env LD_LIBRARY_PATH=$1 NH_MT2=1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 128 1 4096 16384 $ACT > $2 2>&1; echo "NATIVE rot16 $3 $(grep -oE ' sps=[^ ]+|obs=[^ ]+' $2 | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2 3; do run $E/build_v23e $P/v23f_prev_$rep.log "plain v2.3e rep$rep"; run $E/build_v23f $P/v23f_new_$rep.log "plain v2.3f rep$rep"; done
cd $C && python3 check.py --hash-only lines_mt2 > $P/v23f_corpus.log 2>&1; echo "corpus rc=$? $(grep HASHES $P/v23f_corpus.log) $(date -u +%T)" >> $L
grep -q "corpus rc=0 HASHES lines_mt2 16777216 0" $L || stop "CORPUS MISMATCH"
cd $N && python3 build_pgo.py mt2pgo > $N/mt2pgo_v23f.build.out 2>&1; echo "pgo build rc=$? $(grep 'PGO READY' $N/mt2pgo_v23f.build.out) $(date -u +%T)" >> $L
cd $C && python3 check.py --quick lines_mt2pgo > $P/v23f_pgo_gates.log 2>&1; echo "pgo quick gates rc=$? passes=$(grep -c '^PASS' $P/v23f_pgo_gates.log) $(date -u +%T)" >> $L
for rep in 1 2 3; do run $N/engines/mt2pgo_v23e/build $P/v23fpgo_prev_$rep.log "PGO v2.3e rep$rep"; run $N/engines/mt2pgo/build $P/v23fpgo_new_$rep.log "PGO v2.3f rep$rep"; done
N2=/puffertank/experiments/nethack-engine-lines-20261014/engines; mkdir -p $N2/mt2pgo_v23f/build && cp -p $N2/mt2pgo/build/libnethack.so $N2/mt2pgo_v23f/build/
/puffertank/experiments/nethack-headroom-20261015/hw_pair.sh m10 $N2/mt2pgo_v23e/build $N2/mt2pgo_v23f/build 2
echo "counters: $(grep -E 'branch-misses|instructions|cycles' /puffertank/experiments/nethack-headroom-20261015/hw_m10.log | tr '\n' '|')" >> $L
echo "STAGEV23F_DONE $(date -u +%T)" >> $L
