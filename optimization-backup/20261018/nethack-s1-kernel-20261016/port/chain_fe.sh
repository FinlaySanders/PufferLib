#!/bin/bash
until grep -q DG_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb2hd/build PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_hd.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fe.py" ./run3.sh k4cflmb2hdfe
echo FE_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
