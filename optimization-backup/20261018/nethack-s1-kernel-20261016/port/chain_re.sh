#!/bin/bash
until grep -q NEXT_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
/puffertank/experiments/nethack-s1-kernel-20261016/port/timing.sh mb3re /puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cfl/build /puffertank/experiments/nethack-engine-lines-20261014/engines/pk_k4cflmb3/build 3 2 > /puffertank/experiments/nethack-s1-kernel-20261016/port/T_mb3re.summary 2>&1
echo "[$(date -u +%T)] RETIME mb3 vs k4cfl (clean): $(cat /puffertank/experiments/nethack-s1-kernel-20261016/port/T_mb3re.summary | tr '\n' ' ')" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
echo RE_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
