#!/bin/bash
until grep -q "DRAWSITE" /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
/puffertank/experiments/nethack-s1-kernel-20261016/port/box4_mb4.sh > /puffertank/experiments/nethack-s1-kernel-20261016/port/box4_mb4.summary 2>&1
echo "[$(date -u +%T)] BOX4 mb3/mb4/mb2: $(cat /puffertank/experiments/nethack-s1-kernel-20261016/port/box4_mb4.summary | tr '\n' ' ')" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
echo BOX4B_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
