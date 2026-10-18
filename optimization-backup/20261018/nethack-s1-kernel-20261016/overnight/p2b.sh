#!/bin/bash
. /puffertank/experiments/nethack-s1-kernel-20261016/overnight/ovlib.sh
echo "== phase 2b (quiet slot threads) start $(date -u +%T)" >> $OVT
for v in "b_base_a|" "b_fwdblk|PUF_SCHED_FWD_POLL=0" "b_slotcv|PUF_SCHED_SLOT_WAIT=cv" "b_both|PUF_SCHED_FWD_POLL=0 PUF_SCHED_SLOT_WAIT=cv" "b_base_b|" "b_fwdblk2|PUF_SCHED_FWD_POLL=0" "b_both2|PUF_SCHED_FWD_POLL=0 PUF_SCHED_SLOT_WAIT=cv"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
done
echo P2B_DONE >> $OVT
