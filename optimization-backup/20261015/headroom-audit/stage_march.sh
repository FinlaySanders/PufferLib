#!/bin/bash
# Step 0 of TWO_X_PLAN v2: build target. PGO builds of the current source (v2.3f) at -march=x86-64-v2 and -v3; gates, corpus,
# P-core and E-core rot16 A/B against the baseline-x86-64 PGO build (mt2pgo_v23f)
A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014; C=/puffertank/experiments/nethack-compact-state-20261008
X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; L=$A/stage_march.log
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0
echo "march start $(date -u +%T) base $(sha256sum $N/engines/mt2pgo_v23f/build/libnethack.so | cut -c1-8)" > $L
for v in x2:x86-64-v2 x3:x86-64-v3; do n=${v%%:*}; m=${v#*:}
  cd $N && python3 build_pgo.py mt2pgo_$n -march=$m > $A/march_$n.build.out 2>&1; echo "$n build rc=$? $(grep 'PGO READY' $A/march_$n.build.out | cut -c1-40) popcnt=$(objdump -d $N/engines/mt2pgo_$n/build/libnethack.so | grep -c popcnt) $(date -u +%T)" >> $L
  cd $C && python3 check.py --quick lines_mt2pgo_$n > $A/march_${n}_gates.log 2>&1; echo "$n quick gates rc=$? passes=$(grep -c '^PASS' $A/march_${n}_gates.log) $(date -u +%T)" >> $L
  cd $C && python3 check.py --hash-only lines_mt2pgo_$n > $A/march_${n}_corpus.log 2>&1; echo "$n corpus rc=$? $(grep HASHES $A/march_${n}_corpus.log) $(date -u +%T)" >> $L
done
run() { env LD_LIBRARY_PATH=$1 NH_MT2=1 SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $4 $X/replay_sched6 128 1 4096 16384 $ACT > $2 2>&1; echo "$3 $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $2 | tr '\n' ' ') $(date -u +%T)" >> $L; }
for rep in 1 2 3; do for v in v23f x2 x3; do run $N/engines/mt2pgo_$v/build $A/march_p_${v}_$rep.log "PCORE $v rep$rep" 2; done; done
for rep in 1 2; do for v in v23f x2 x3; do run $N/engines/mt2pgo_$v/build $A/march_e_${v}_$rep.log "ECORE $v rep$rep" 16; done; done
echo MARCH_DONE >> $L
