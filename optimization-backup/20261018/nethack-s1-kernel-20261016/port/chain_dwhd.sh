#!/bin/bash
B=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb2/build; P0="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py"
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=$B PATCHES="$P0 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_dw.py" ./run3.sh k4cflmb2dw
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=$B PATCHES="$P0 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_hd.py" ./run3.sh k4cflmb2hd
echo DWHD_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
