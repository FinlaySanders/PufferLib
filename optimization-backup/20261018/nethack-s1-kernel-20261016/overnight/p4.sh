#!/bin/bash
# Phase 4a: next-game prefetch. Engine pf1 = pk_lg + nle_prefetch (PGO, same flags); gates = exact replay hashes; A/B on the champion bench.
O=/puffertank/experiments/nethack-s1-kernel-20261016/overnight; OVT=$O/OV.txt; N=/puffertank/experiments/nethack-engine-lines-20261014
E=/puffertank/experiments/nethack-s1-kernel-20261016/engines/pf1; X=/puffertank/experiments/nethack-scheduler-20261012
FL="-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training"
echo "== phase 4a (next-game prefetch) start $(date -u +%T)" >> $OVT
[ -e $N/engines/pf1 ] || ln -s $E $N/engines/pf1
(cd $N && python3 build_pgo.py pf1 $FL > $O/pgo_pf1.out 2>&1); echo "   pgo pf1 rc=$? $(grep 'PGO READY' $O/pgo_pf1.out | head -1 | cut -c1-80)" >> $OVT
nm -D $E/build/libnethack.so | grep -q " T nle_prefetch$" && echo "   pf1 exports nle_prefetch" >> $OVT || { echo "   pf1 MISSING nle_prefetch; abort" >> $OVT; echo P4A_DONE >> $OVT; exit 1; }
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
gate() { # tag corpus warm want_obs
  env LD_LIBRARY_PATH=$E/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=8192 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 4 $X/replay_sched6 128 1 $3 8192 $2 > $O/gate_$1.log 2>&1
  h=$(grep -oE 'obs=[0-9a-f]+' $O/gate_$1.log | head -1); s=$(grep -oE ' sps=[0-9.]+' $O/gate_$1.log | head -1)
  echo "   gate $1 $h$s (want obs=$4) $([ "$h" = "obs=$4" ] && echo SAME || echo DIFFERS)" >> $OVT; [ "$h" = "obs=$4" ]
}
gate comp /puffertank/experiments/nethack-comprehensive-20261008/actions 4096 eb8b0ad16460389b && gate champ /puffertank/experiments/nethack-s1-kernel-20261016/champcorpus/actions 20480 2b81b3ae77721749 || { echo "   GATE FAILED; abort" >> $OVT; echo P4A_DONE >> $OVT; exit 1; }
cd /puffertank/experiments/nethack-scheduler-20261012/trainer/source_cs && NVCC_EXTRA="$(cat ../build_flags.txt | tr -d '\n') -DPI_MINBLOCKS=2" ./build.sh nethack puffer_sched_v69pf > $O/build_v69pf.log 2>&1; echo "   build v69pf rc=$?" >> $OVT; cp puffer_sched_v69pf ../binaries/sched_v69pf
. $O/ovlib.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v69pf
L="LD_LIBRARY_PATH=$E/build"
for v in "pf_off_a|$L" "pf_on_a|$L PUF_SCHED_PREFETCH_GAME=1" "pf_off_b|$L" "pf_on_b|$L PUF_SCHED_PREFETCH_GAME=1" "pklg_off|" "pf_on_c|$L PUF_SCHED_PREFETCH_GAME=1" "pf_off_c|$L"; do
  bench "${v%%|*}" "PUF_SCHED_TRACE=1 ${v#*|}"
done
echo P4A_DONE >> $OVT
