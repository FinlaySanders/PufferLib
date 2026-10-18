#!/bin/bash
until grep -q NEXT_ALL_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
/puffertank/experiments/nethack-s1-kernel-20261016/floor/drawsite.sh > /puffertank/experiments/nethack-s1-kernel-20261016/floor/drawsite.log 2>&1
echo "[$(date -u +%T)] DRAWSITE $(tail -3 /puffertank/experiments/nethack-s1-kernel-20261016/floor/drawsite.log | tr '\n' ' ')" >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
