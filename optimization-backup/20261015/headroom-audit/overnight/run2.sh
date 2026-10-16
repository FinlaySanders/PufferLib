#!/bin/bash
# appendix to the overnight queue: S2 (observation) callgrind with cache simulation on the current packer header; trainer-pool harness
# env bound for base vs the best experiment build
O=/puffertank/experiments/nethack-headroom-20261015/overnight; A=/puffertank/experiments/nethack-headroom-20261015; N=/puffertank/experiments/nethack-engine-lines-20261014
ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions; BASE=$N/engines/mt2pgo_v23f/build
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
log() { echo "[$(date -u +%T)] $*" >> $O/LOG.txt; }
while ! grep -q OVERNIGHT_DONE $O/LOG.txt 2>/dev/null; do sleep 30; done
env LD_LIBRARY_PATH=$N/engines/mt2pgo_g/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=512 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c 2 \
  valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --cache-sim=yes --callgrind-out-file=$O/E1_packer.cg.out $A/replay_cgtp 64 1 4096 512 $ACT > $O/E1_packer.log 2>&1
callgrind_annotate $O/E1_packer.cg.out $A/headers_audit/source/ocean/nethack/nethack.h > $O/E1_packer_annot.txt 2>&1; log "E1 packer callgrind done"
for r in 1 2; do for e in base v3e1e6; do L=$BASE; [ $e = v3e1e6 ] && L=$N/engines/ov_v3e1e6/build; [ -f $L/libnethack.so ] || continue
  for rt in 0 350; do env LD_LIBRARY_PATH=$L POOL_FWD_US=$rt $A/replay_poolA 2048 24 8192 2048 $ACT > $O/E2_pool_${e}_rt${rt}_$r.log 2>&1
    echo "POOL $e rt$rt rep$r $(grep -oE ' sps=[0-9.]+|obs=[^ ]+' $O/E2_pool_${e}_rt${rt}_$r.log | tr '\n' ' ')" >> $O/AB.txt; done; done; done; log "E2 pool bound done"
python3 $O/summarize.py > $O/OVERNIGHT_RESULTS.md 2>&1
grep POOL $O/AB.txt >> $O/OVERNIGHT_RESULTS.md
log "APPENDIX_DONE"
