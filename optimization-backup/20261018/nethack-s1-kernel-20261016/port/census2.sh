#!/bin/bash
# CG build of the current tree + census patch; NH_MT2_STATS census over 16 games (warm 4096 + 512) on cpu 31
SRC=/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source; X=/puffertank/experiments/nethack-scheduler-20261012
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; d=/puffertank/experiments/nethack-engine-lines-20261014/engines/census
rm -rf $d; mkdir -p $d; cp -a $SRC $d/source
for p in /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_sl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_census.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_census2.py; do python3 $p $d/source > /dev/null || exit 1; done
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
CGFL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
cmake -S $d/source -B $d/build_cg -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" "-DCMAKE_CXX_FLAGS=-fno-semantic-interposition -g -DNH_MT2_CG $CGFL" $deps > $d/cg_configure.log 2>&1 && cmake --build $d/build_cg --target nethack -j8 > $d/cg_build.log 2>&1 || { echo CENSUS_BUILD_FAILED; exit 1; }
env NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 NH_MT2_STATS=/puffertank/experiments/nethack-s1-kernel-20261016/census2.txt LD_LIBRARY_PATH=$d/build_cg SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 31 $X/replay_sched6 16 1 4096 512 $ACT > /puffertank/experiments/nethack-s1-kernel-20261016/census2_run.log 2>&1
grep -c SL_ORACLE /puffertank/experiments/nethack-s1-kernel-20261016/census2_run.log; echo CENSUS_DONE
