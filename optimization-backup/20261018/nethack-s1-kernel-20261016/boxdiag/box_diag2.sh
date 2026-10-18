#!/bin/bash
# box diagnostic: best2 vs best5 box runs with a 4x longer measured window (8192 steps), 3 alternated reps, with a 0.5 s sampler
# (P/E average MHz, package temperature) and host perf stat (cycles, instructions per core type) on the measured window
B=/puffertank/experiments/nethack-s1-kernel-20261016/boxdiag; W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
N=/puffertank/experiments/nethack-engine-lines-20261014/engines; D=/puffertank/docker/perf_rot; ACT=/puffertank/experiments/nethack-comprehensive-20261008/actions
until grep -q KSHAPE2_DONE $LOG; do sleep 10; done
export NETHACKDIR=/puffertank/experiments/nethack-perf-20260917/dat NH_ZT_MASK=0 NH_MT2=1
sampler() { while [ -e $B/SAMPLING ]; do
    t=$(date +%s.%N); tp=$(cat /sys/class/hwmon/hwmon4/temp1_input)
    awk -v t=$t -v tp=$tp '/^processor/{c=$3} /^cpu MHz/{if (c < 16) {p += $4; np++} else {e += $4; ne++}} END{printf "%.2f %.1f %.0f %.0f\n", t, tp/1000, p/np, e/ne}' /proc/cpuinfo
    sleep 0.5; done > $1; }
echo "[$(date -u +%T)] BOXDIAG start" >> $LOG
for r in 1 2 3; do for e in best2 best5; do
  tag=pkd${e}r$r; cp -p /puffertank/experiments/nethack-headroom-20261015/replay_pkA $B/replay_$tag
  k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
  printf "PATTERN='replay_%s 2048'\nMODE='stat'\nEVENTS='cpu_core/cycles/u,cpu_core/instructions/u,cpu_core/mem_load_retired.l2_miss/u,cpu_core/longest_lat_cache.miss/u,cpu_atom/cycles/u,cpu_atom/instructions/u,cpu_atom/mem_load_uops_retired.l2_miss/u,cpu_atom/longest_lat_cache.miss/u,task-clock'\nDURATION='14'\nDELAY='22'\n" $tag > $D/requests/${k}_$tag.req.tmp && mv $D/requests/${k}_$tag.req.tmp $D/requests/${k}_$tag.req
  touch $B/SAMPLING; sampler $B/samples_$tag.txt & sp=$!
  t0=$(date +%s.%N)
  env LD_LIBRARY_PATH=$N/pk_$e/build SCHED_GROUPFILL=0 SCHED_LAZY=1 SCHED_C=1 SCHED_BORROW_US=0 SCHED_EVENT=1 SCHED_SEG=128 SCHED_WIN_US=0 SCHED_FWD_US=0 $B/replay_$tag 2048 24 8192 8192 $ACT > $B/run_$tag.log 2>&1
  t1=$(date +%s.%N); rm -f $B/SAMPLING; wait $sp
  echo "$tag t0=$t0 t1=$t1 $(grep -oE ' sps=[0-9.]+| warm_seconds=[0-9.]+| seconds=[0-9.]+|obs=[^ ]+' $B/run_$tag.log | tr '\n' ' ')" >> $B/RUNS.txt
  t=0; while [ ! -f $D/done/${k}_$tag.req ] && [ $t -lt 60 ]; do sleep 2; t=$((t+2)); done
  cp $D/results/$tag.txt $B/stat_$tag.txt 2>/dev/null
done; done
for c in 2 16; do tag=pkdsc$c; cp -p /puffertank/experiments/nethack-headroom-20261015/replay_pkA $B/replay_$tag
  k=$(( $(ls $D/done | sed 's/_.*//' | sort -n | tail -1) + 1 ))
  printf "PATTERN='replay_%s 128'\nMODE='stat'\nEVENTS='cpu_core/cycles/u,cpu_core/instructions/u,cpu_core/mem_load_retired.l2_miss/u,cpu_core/longest_lat_cache.miss/u,cpu_atom/cycles/u,cpu_atom/instructions/u,cpu_atom/mem_load_uops_retired.l2_miss/u,cpu_atom/longest_lat_cache.miss/u,task-clock'\nDURATION='14'\nDELAY='26'\n" $tag > $D/requests/${k}_$tag.req.tmp && mv $D/requests/${k}_$tag.req.tmp $D/requests/${k}_$tag.req
  env LD_LIBRARY_PATH=$N/pk_best5/build SCHED_C=1 SCHED_A=16 SCHED_GROUPFILL=1 SCHED_SEG=8192 SCHED_PIN=0 SCHED_STEAL=0 SCHED_FWD_US=0 taskset -c $c $B/replay_$tag 128 1 8192 8192 $ACT > $B/run_$tag.log 2>&1
  echo "$tag $(grep -oE ' sps=[0-9.]+' $B/run_$tag.log | tr '\n' ' ')" >> $B/RUNS_SC.txt
  t=0; while [ ! -f $D/done/${k}_$tag.req ] && [ $t -lt 60 ]; do sleep 2; t=$((t+2)); done
  cp $D/results/$tag.txt $B/stat_$tag.txt 2>/dev/null; done
python3 $B/analyze.py >> $LOG
echo BOXDIAG_DONE >> $LOG
