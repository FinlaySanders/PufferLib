#!/bin/bash
# after k4b: the far-lane batch on top of k4b, A/B against pk_k4b, then counters
while ! grep -q K4B_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 20; done
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4b/build PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4b.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py" ./run2.sh fl && /puffertank/experiments/nethack-headroom-20261015/hw_pair.sh fl /puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4b/build /puffertank/experiments/nethack-engine-lines-20261014/engines/pk_fl/build 2
echo FL_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
