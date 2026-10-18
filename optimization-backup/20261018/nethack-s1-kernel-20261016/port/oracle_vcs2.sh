#!/bin/bash
# CG oracle build of best3 + vcs2 (VCS/VCS2 oracles), 128 games warm 4096 + 16384 on cpu 31; holds CENSUS_RUNNING
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; touch $W/CENSUS_RUNNING
SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; d=/puffertank/experiments/nethack-engine-lines-20261014/engines/oracle_vcs2
rm -rf $d; mkdir -p $d; cp -a $SRC $d/source
for p in k4c fl mb2 hd fe em gs ds2 ns2 dc vcs2; do python3 $W/patch_$p.py $d/source > /dev/null || { echo "[$(date -u +%T)] VCS2 PATCH FAILED $p" >> $W/LOG.txt; rm -f $W/CENSUS_RUNNING; exit 1; }; done
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
CGFL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
cmake -S $d/source -B $d/build_cg -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" "-DCMAKE_CXX_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" $deps > $d/cg_configure.log 2>&1 && cmake --build $d/build_cg --target nethack -j8 > $d/cg_build.log 2>&1 || { echo "[$(date -u +%T)] VCS2 BUILD FAILED" >> $W/LOG.txt; rm -f $W/CENSUS_RUNNING; exit 1; }
env NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 LD_LIBRARY_PATH=$d/build_cg SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=16384 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 31 $X/replay_sched6 128 1 4096 16384 $ACT > $W/oracle_vcs2_run.log 2>&1
echo "[$(date -u +%T)] VCS2 oracle (best3 + vcs2, 128 games): VCS2_ORACLE=$(grep -c VCS2_ORACLE $W/oracle_vcs2_run.log) VCS_ORACLE=$(grep -c 'VCS_ORACLE' $W/oracle_vcs2_run.log) K4_ORACLE=$(grep -c K4_ORACLE $W/oracle_vcs2_run.log) $(grep -oE 'obs=[^ ]+' $W/oracle_vcs2_run.log | head -1) $(grep 'VCS hits' $W/oracle_vcs2_run.log)" >> $W/LOG.txt
rm -f $W/CENSUS_RUNNING; echo VCS2_ORACLE_DONE >> $W/LOG.txt
