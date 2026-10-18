#!/bin/bash
# wait for a trainer launched with the glibc huge-page tunable, sample its huge-page usage 60 s in
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
while true; do
  for p in $(pgrep -f "sched_v68p train"); do
    if tr '\0' '\n' < /proc/$p/environ 2>/dev/null | grep -q "glibc.malloc.hugetlb=1"; then
      t=0; while [ $t -lt 60 ] && [ -d /proc/$p ]; do sleep 5; t=$((t+5)); done
      echo "      thp probe pid $p: AnonHugePages $(grep AnonHugePages /proc/$p/smaps_rollup 2>/dev/null | awk '{print $2}') kB, Rss $(grep '^Rss' /proc/$p/smaps_rollup 2>/dev/null | awk '{print $2}') kB" >> $O/OV.txt
      exit 0
    fi
  done
  grep -q P2C_DONE $O/OV.txt && exit 0
  sleep 5
done
