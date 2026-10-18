#!/bin/bash
# draw-site census: plain Release build of the current tree + patch_drawsite.py; runs warm-only and warm+512 so the difference is
# the mature window; per-site counts and sum(1/n) per agent step
X=/puffertank/experiments/nethack-scheduler-20261012; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; d=/puffertank/experiments/nethack-engine-lines-20261014/engines/drawsite
rm -rf $d; mkdir -p $d; cp -a /puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb3/source $d/source; python3 /puffertank/experiments/nethack-s1-kernel-20261016/floor/patch_drawsite.py $d/source || exit 1
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
cmake -S $d/source -B $d/build -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON "-DCMAKE_C_FLAGS=-fno-semantic-interposition -DNH_DRAWSITE $FL" "-DCMAKE_CXX_FLAGS=-fno-semantic-interposition -DNH_DRAWSITE $FL" $deps > $d/configure.log 2>&1 && cmake --build $d/build --target nethack -j16 > $d/build.log 2>&1 || { echo DRAWSITE_BUILD_FAILED; exit 1; }
for m in "w 1" "m 512"; do set -- $m
  env NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1 NH_DS_OUT=/puffertank/experiments/nethack-s1-kernel-20261016/floor/ds_$1.txt LD_LIBRARY_PATH=$d/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=$2 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 $X/replay_sched6 16 1 4096 $2 $ACT > /puffertank/experiments/nethack-s1-kernel-20261016/floor/ds_run_$1.log 2>&1
  echo "$1 $(grep -oE 'sps=[0-9.]+|obs=[^ ]+' /puffertank/experiments/nethack-s1-kernel-20261016/floor/ds_run_$1.log | tr '\n' ' ')"; done
echo DRAWSITE_DONE
