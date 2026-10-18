#!/bin/bash
# hunt builds: gcc and clang, -O1 -g no inlining, frame pointers, no LTO, RNG draw trace with callers
H=/puffertank/experiments/nethack-phase-batch-20261017/hunt; N=/puffertank/experiments/nethack-engine-lines-20261014
deps=""; for dep in BZIP2 DEBOOST_CONTEXT PYBIND11; do deps="$deps -DFETCHCONTENT_SOURCE_DIR_$dep=/puffertank/pufferlib/vendor/fast-nle/build/_deps/$(echo $dep | tr A-Z a-z)-src"; done
rm -rf $H/src; cp -a $N/engines/pk_c7/source $H/src; python3 $H/patch_rngtrace.py $H/src || exit 1
FL="-fno-semantic-interposition -O1 -g -fno-inline -fno-omit-frame-pointer -fno-optimize-sibling-calls -march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0"
CL="-Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-function-pointer-types -Wno-error=implicit-int"
cmake -S $H/src -B $H/gcc -DCMAKE_BUILD_TYPE=RelWithDebInfo -DNLE_TLS_INITIAL_EXEC=ON "-DCMAKE_C_FLAGS=$FL" "-DCMAKE_CXX_FLAGS=$FL" "-DCMAKE_C_FLAGS_RELWITHDEBINFO=" "-DCMAKE_CXX_FLAGS_RELWITHDEBINFO=" $deps > $H/gcc_cfg.log 2>&1 && cmake --build $H/gcc --target nethack -j8 > $H/gcc_build.log 2>&1 || echo GCC_FAIL
cmake -S $H/src -B $H/clang -DCMAKE_BUILD_TYPE=RelWithDebInfo -DNLE_TLS_INITIAL_EXEC=ON -DCMAKE_C_COMPILER=clang-18 -DCMAKE_CXX_COMPILER=clang++-18 "-DCMAKE_C_FLAGS=$FL $CL" "-DCMAKE_CXX_FLAGS=$FL $CL" "-DCMAKE_C_FLAGS_RELWITHDEBINFO=" "-DCMAKE_CXX_FLAGS_RELWITHDEBINFO=" $deps > $H/clang_cfg.log 2>&1 && cmake --build $H/clang --target nethack -j8 > $H/clang_build.log 2>&1 || echo CLANG_FAIL
ls -la $H/gcc/libnethack.so $H/clang/libnethack.so
