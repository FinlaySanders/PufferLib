#!/bin/bash
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v68p
echo "== phase 2c (slot threads off worker P-cores; sched_v68p) start $(date -u +%T)" >> $OVT
for v in "c_base_a|" "c_thp|GLIBC_TUNABLES=glibc.malloc.hugetlb=1" "c_p7s2|PUF_POOL_WORKERS=23 PUF_SCHED_SLOTS=2 PUF_SCHED_SLOT_CPUS=14,15" "c_p6s4|PUF_POOL_WORKERS=22 PUF_SCHED_SLOT_CPUS=12,13,14,15" \
         "c_p7s4|PUF_POOL_WORKERS=23 PUF_SCHED_SLOT_CPUS=14,15,14,15" "c_base_b|" "c_sl2|PUF_SCHED_SLOTS=2" "c_p7s3|PUF_POOL_WORKERS=23 PUF_SCHED_SLOTS=3 PUF_SCHED_SLOT_CPUS=14,15,15" "c_base_c|" \
         "c_bd10|PUF_SCHED_BORROW_US=10" "c_bd30|PUF_SCHED_BORROW_US=30" "c_sl3|PUF_SCHED_SLOTS=3" "c_base_d|" "c_bd80|PUF_SCHED_BORROW_US=80" "c_lag2|PUF_SCHED_LAG_K=2.0" "c_thp2|GLIBC_TUNABLES=glibc.malloc.hugetlb=1" "c_base_e|"; do
  ( sleep 150; p=$(pgrep -f "sched_v68p train" | head -1); [ -n "$p" ] && echo "      ${v%%|*} AnonHugePages $(grep AnonHugePages /proc/$p/smaps_rollup | awk '{print $2}') kB" >> $OVT ) &
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"; wait
done
echo P2C_DONE >> $OVT
