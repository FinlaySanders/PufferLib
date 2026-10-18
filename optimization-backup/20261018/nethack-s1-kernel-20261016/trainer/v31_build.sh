#!/bin/bash
until grep -q V30_DONE /puffertank/experiments/nethack-s1-kernel-20261016/trainer/V30.txt 2>/dev/null; do sleep 10; done
cd /puffertank/experiments/nethack-scheduler-20261012/trainer/source_cs && NVCC_EXTRA="$(cat ../build_flags.txt | tr -d '\n')" timeout 900 ./build.sh nethack puffer_sched_v31 > ../sched_v31-build.log 2>&1; echo rc=$? >> ../sched_v31-build.log
cp puffer_sched_v31 ../binaries/sched_v31 && echo V31_BUILT >> /puffertank/experiments/nethack-s1-kernel-20261016/trainer/V30.txt
