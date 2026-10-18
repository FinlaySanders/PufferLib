#!/bin/bash
# after QUICK_DONE: quick clang sanity compile (no PGO) of pk_c7 source, beside the gold twin build (no timing runs overlap)
P=/puffertank/experiments/nethack-phase-batch-20261017; N=/puffertank/experiments/nethack-engine-lines-20261014
until grep -q QUICK_DONE $P/Q.txt 2>/dev/null; do sleep 5; done
d=$P/clang_sanity; rm -rf $d; mkdir -p $d
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
FL="-fno-semantic-interposition -march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection"
cmake -S $N/engines/pk_c7/source -B $d -DCMAKE_BUILD_TYPE=Release -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON -DCMAKE_C_COMPILER=clang-18 -DCMAKE_CXX_COMPILER=clang++-18 -DCMAKE_AR=/usr/bin/llvm-ar-18 -DCMAKE_RANLIB=/usr/bin/llvm-ranlib-18 "-DCMAKE_C_FLAGS=$FL" "-DCMAKE_CXX_FLAGS=$FL" $deps > $P/clang_sanity_configure.log 2>&1 && nice cmake --build $d --target nethack -j8 > $P/clang_sanity_build.log 2>&1
echo "CLANG_SANITY rc=$? $(ls -la $d/libnethack.so 2>&1 | awk '{print $5}')" >> $P/Q.txt
