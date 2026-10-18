#!/bin/bash
# Phase 4b: targeted prefetch subsets (engine pf2: NLE_PREFETCH_MASK / NLE_PREFETCH_HINT), on the new best scheduler config.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; OVT=$O/OV.txt; N=/puffertank/experiments/nethack-engine-lines-20261014
E=/puffertank/experiments/nethack-s1-kernel-20261016/engines/pf2; X=/puffertank/experiments/nethack-scheduler-20261012
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training"
echo "== phase 4b (prefetch subsets, engine pf2) start $(date -u +%T)" >> $OVT
[ -e $N/engines/pf2 ] || ln -s $E $N/engines/pf2
(cd $N && python3 build_pgo.py pf2 $FL > $O/pgo_pf2.out 2>&1); echo "   pgo pf2 rc=$? $(grep 'PGO READY' $O/pgo_pf2.out | head -1 | cut -c1-60)" >> $OVT
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
gate() { env LD_LIBRARY_PATH=$E/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=8192 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $X/replay_sched6 128 1 $3 8192 $2 > $O/gate2_$1.log 2>&1
  h=$(grep -oE 'obs=[0-9a-f]+' $O/gate2_$1.log | head -1); echo "   gate pf2 $1 $h $(grep -oE ' sps=[0-9.]+' $O/gate2_$1.log | head -1) $([ "$h" = "obs=$4" ] && echo SAME || echo DIFFERS)" >> $OVT; [ "$h" = "obs=$4" ]; }
gate comp /puffertank/experiments/nethack-comprehensive-20261008/actions 4096 eb8b0ad16460389b && gate champ /puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions 20480 2b81b3ae77721749 || { echo "   GATE FAILED; abort" >> $OVT; echo P4B_DONE >> $OVT; exit 1; }
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v70m
L="LD_LIBRARY_PATH=$E/build PUF_SCHED_SLOTS=2 PUF_SCHED_LAG_K=2.0"; ON="PUF_SCHED_PREFETCH_GAME=1"
for v in "g_off_a|$L" "g_obs|$L $ON NLE_PREFETCH_MASK=1" "g_rng|$L $ON NLE_PREFETCH_MASK=16" "g_off_b|$L" "g_loc|$L $ON NLE_PREFETCH_MASK=2" \
         "g_obsrng|$L $ON NLE_PREFETCH_MASK=17" "g_allL3|$L $ON NLE_PREFETCH_MASK=63 NLE_PREFETCH_HINT=2" "g_off_c|$L" "g_u|$L $ON NLE_PREFETCH_MASK=8"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
done
echo P4B_DONE >> $OVT
