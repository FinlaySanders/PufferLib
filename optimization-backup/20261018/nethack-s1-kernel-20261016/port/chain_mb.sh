#!/bin/bash
/puffertank/experiments/nethack-s1-kernel-20261016/gold/profile.sh mb /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb.py &
cd /puffertank/experiments/nethack-s1-kernel-20261016/port && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cfl/build PATCHES="/puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb.py" WAIT_FOR=/puffertank/experiments/nethack-s1-kernel-20261016/gold/mb/LOG.txt ./run2.sh k4cflmb
wait
echo MB_ALL_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
