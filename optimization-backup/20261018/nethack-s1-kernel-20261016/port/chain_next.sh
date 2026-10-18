#!/bin/bash
# after mb3: quick A/Bs (P x3, E x2) of the out-of-line dochug and the sleeping exit, each on top of mb3; census on the side
until grep -q MB3_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
B=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb3/build
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && QUICK=1 BASELIB=$B PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_ni.py" ./run3.sh k4cflmb3ni
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && QUICK=1 BASELIB=$B PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_sl.py" ./run3.sh k4cflmb3sl
echo NEXT_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
