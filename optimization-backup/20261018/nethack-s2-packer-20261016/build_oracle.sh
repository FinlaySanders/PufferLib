#!/bin/bash
# replay harness against a packer variant: build.sh <variant> [engine_dir]; output replay_<variant>
set -e
S2=/puffertank/experiments/nethack-s2-packer-20261016; R=/puffertank/experiments/nethack-engine-scaling-20261010; X=/puffertank/experiments/nethack-scheduler-20261012
V=$1; ENG=${2:-/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb2}
INC="-I$S2/$V -I$R/harness_cohort -I$R/harness_cohort/source/src -I$S2/$V/source/ocean/nethack -I$ENG/source/include -I/puffertank/pufferlib/raylib-5.5_linux_amd64/include -I/usr/local/cuda/include -I/puffertank/pufferlib/vendor/fast-nle/build/_deps/deboost_context-src/include"
taskset -c 28-31 cc -O2 -g -pthread -DNVTX_DISABLE $INC /puffertank/experiments/nethack-s2-packer-20261016/replay_s2.c -L$ENG/build -lnethack -lm -ldl -DNH_MASK_ORACLE -o $S2/replay_${V}_oracle
