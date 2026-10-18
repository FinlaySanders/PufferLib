#!/bin/bash
# replay harness (replay_s2.c: scheduler + MASKHASH) against a packer variant: build.sh <variant> [engine_dir] -> replay_<variant>
set -e
E=/puffertank/experiments/nethack-s2-sweep-20261016; R=/puffertank/experiments/nethack-engine-scaling-20261010
V=$1; ENG=${2:-/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best4}
INC="-I$E/$V -I$R/harness_cohort -I$R/harness_cohort/source/src -I$E/$V/source/ocean/nethack -I$R/harness_cohort/source/ocean/nethack -I$ENG/source/include -I/puffertank/pufferlib/raylib-5.5_linux_amd64/include -I/usr/local/cuda/include -I/puffertank/pufferlib/vendor/fast-nle/build/_deps/deboost_context-src/include"
cc -O2 -g -pthread -DNVTX_DISABLE $INC /puffertank/experiments/nethack-s2-packer-20261016/replay_s2.c -L$ENG/build -lnethack -lm -ldl -o $E/replay_$V
