#!/bin/bash
until grep -q V33_DONE /puffertank/experiments/nethack-s1-kernel-20261016/trainer/V33.txt 2>/dev/null; do sleep 10; done
cd /puffertank/experiments/nethack-scheduler-20261012/trainer/source_cs && NVCC_EXTRA="$(cat ../build_flags.txt | tr -d '\n')" timeout 900 ./build.sh nethack puffer_sched_v34 > ../sched_v34-build.log 2>&1; echo rc=$? >> ../sched_v34-build.log
cp puffer_sched_v34 ../binaries/sched_v34 && echo V34_BUILT >> /puffertank/experiments/nethack-s1-kernel-20261016/trainer/V33.txt || echo V34_BUILD_FAILED >> /puffertank/experiments/nethack-s1-kernel-20261016/trainer/V33.txt
