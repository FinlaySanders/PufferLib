#!/bin/bash
# callgrind harness (replay_cgt.c: instrumentation on for the measured window only) against a packer variant -> replay_cg_<variant>
set -e
E=/puffertank/experiments/nethack-s2-sweep-20261016; R=/puffertank/experiments/nethack-engine-scaling-20261010
V=$1; ENG=${2:-/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best5}
INC="-I$E/$V -I$R/harness_cohort -I$R/harness_cohort/source/src -I$E/$V/source/ocean/nethack -I$R/harness_cohort/source/ocean/nethack -I$ENG/source/include -I/puffertank/pufferlib/raylib-5.5_linux_amd64/include -I/usr/local/cuda/include -I/puffertank/pufferlib/vendor/fast-nle/build/_deps/deboost_context-src/include"
cc -O2 -g -pthread -DNVTX_DISABLE $INC /puffertank/experiments/nethack-headroom-20261015/replay_cgt.c -L$ENG/build -lnethack -lm -ldl -o $E/replay_cg_$V
