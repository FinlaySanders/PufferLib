#!/bin/bash
until grep -q BEST2_DONE /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt; do sleep 10; done
/puffertank/experiments/nethack-s1-kernel-20261016/port/census3.sh > /puffertank/experiments/nethack-s1-kernel-20261016/port/census3.nohup.log 2>&1
grep "^window" /puffertank/experiments/nethack-s1-kernel-20261016/census3.txt >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
echo CENSUS3_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
