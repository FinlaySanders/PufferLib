#!/bin/bash
# after mb3: quick A/Bs (P x3, E x2), each on top of mb3: sleeping exit, door masks + leprechaun, forced-inline dochug
until grep -q MB3_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
B=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb3/build; P0="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py"
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && QUICK=1 BASELIB=$B PATCHES="$P0 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_sl.py" ./run3.sh k4cflmb3sl
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && QUICK=1 BASELIB=$B PATCHES="$P0 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb4.py" ./run3.sh k4cflmb3mb4
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && QUICK=1 BASELIB=$B PATCHES="$P0 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fi.py" ./run3.sh k4cflmb3fi
echo NEXT_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
