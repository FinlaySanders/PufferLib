#!/bin/bash
until grep -q PROF_BEST2_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
P="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_hd.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fe.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_em.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_gs.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_ds2.py"
/puffertank/experiments/nethack-s1-kernel-20261016/gold/prescreen.sh nd best2 $P /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_ns2.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_dc.py
r=$(tail -1 /puffertank/experiments/nethack-s1-kernel-20261016/gold/PRESCREEN.txt); echo "[$(date -u +%T)] $r" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
pct=$(echo "$r" | grep -oE '\(([+-][0-9.]+)%\)' | tr -d '()%+')
if python3 -c "import sys; sys.exit(0 if float('$pct') <= -0.3 else 1)"; then
  cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best2/build PATCHES="$P /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_ns2.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_dc.py" ./run3.sh best3
else echo "[$(date -u +%T)] nd below the 0.3% instruction bar: not timed" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; fi
echo ND_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
