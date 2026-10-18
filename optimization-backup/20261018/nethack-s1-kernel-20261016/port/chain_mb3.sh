#!/bin/bash
until grep -q MB2_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
/puffertank/experiments/nethack-s1-kernel-20261016/gold/profile.sh mb3 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cfl/build PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb3.py" ./run2.sh k4cflmb3
echo MB3_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
