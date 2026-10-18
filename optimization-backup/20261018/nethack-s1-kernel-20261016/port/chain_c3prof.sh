#!/bin/bash
/puffertank/experiments/nethack-s1-kernel-20261016/port/census3.sh > /puffertank/experiments/nethack-s1-kernel-20261016/port/census3.nohup.log 2>&1
grep "^window" /puffertank/experiments/nethack-s1-kernel-20261016/census3.txt >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
echo CENSUS3B_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
/puffertank/experiments/nethack-s1-kernel-20261016/gold/profile.sh best2 /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_k4c.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fl.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_mb2.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_hd.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_fe.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_em.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_gs.py /puffertank/experiments/nethack-s1-kernel-20261016/port/patch_ds2.py
echo PROF_BEST2_DONE >> /puffertank/experiments/nethack-s1-kernel-20261016/port/LOG.txt
