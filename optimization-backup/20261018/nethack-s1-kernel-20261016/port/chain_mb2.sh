#!/bin/bash
# records first on a quiet machine (precise branch misses need an idle SMT sibling), then exactness and timing
/puffertank/experiments/nethack-s1-kernel-20261016/gold/profile.sh mb2 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cfl/build PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py" ./run2.sh k4cflmb2
echo MB2_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
