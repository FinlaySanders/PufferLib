#!/bin/bash
# Phase 2r: per-stage share of nh_front_kernel block cycles (NH_FRONT_PROF=1: stamp + __syncthreads between stages; profiling only).
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v75p
. $O/night.env
echo "== phase 2r (front-kernel stage profile; sched_v75p) start $(date -u +%T)" >> $OVT
bench r_prof "$NIGHT NH_FRONT_PROF=1"
grep "^NH_FRONT_PROF" $R/ov_r_prof/run.log | tail -2 | sed 's/^/      /' >> $OVT
bench r_v75 "$NIGHT"
echo P2R_DONE >> $OVT
