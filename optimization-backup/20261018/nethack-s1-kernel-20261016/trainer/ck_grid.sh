#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v56g
C="PUF_MUON_GROUPED=1 PUF_MUON_LANES=1 CUDA_MODULE_LOADING=EAGER PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1 PUF_SCHED_FOLD=1 NH_FRONT_FUSED=1 PUF_SCHED_TABLES=1"
run() { tag=ck_$1; S=$T/run_$tag.sh; P="PUF_LIVE_PROOF=1 "; [ "$4" = proof ] && P="XX"
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless $3#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3 $2#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $C#" -e "s#$P##" $SRC > $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; mkdir -p $R/$tag
  nvidia-smi -q -d PERFORMANCE | grep -A6 "Event Reasons Counters" > $R/$tag/thr_before.txt
  nvidia-smi --query-gpu=timestamp,clocks.sm,clocks.mem,power.draw,temperature.gpu,utilization.gpu,clocks_event_reasons.active --format=csv,noheader,nounits -lms 50 > $R/$tag/clk.csv & NV=$!
  timeout 900 $S "$R/$tag" > /dev/null 2>&1; L=$R/$tag/run.log; kill $NV
  nvidia-smi -q -d PERFORMANCE | grep -A6 "Event Reasons Counters" > $R/$tag/thr_after.txt
  python3 - $L $1 >> $T/CK.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
tr = [float(x) for x in re.findall(r'Train\s+(\d+)ms', s)]; ev = [float(x) for x in re.findall(r'Evaluate\s+(\d+)ms', s)]
err = [l for l in s.split('\n') if 'Assertion' in l and 'run_train' not in l][:1]
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms dashboard Train {tr[-1] if tr else 0:.0f} ms Evaluate {ev[-1] if ev else 0:.0f} ms {err[0][-120:] if err else ""}')
PY
}
run shared "" ""
run t32 "PUF_GREEN_SM=32 PUF_GREEN_TRAIN=1" ""
run sync_g32 "PUF_GREEN_SM=32" "--base.async=0"
python3 - >> $T/CK.txt <<'PY2'
import statistics as st
R = '/puffertank/experiments/nethack-24h-20261009/runs'
for t in ('shared', 't32', 'sync_g32'):
    rows = [l.split(', ') for l in open(f'{R}/ck_{t}/clk.csv') if l.count(',') >= 6]
    rows = [r for r in rows if r[5].strip() not in ('0',)]
    n = len(rows); rows = rows[n // 3: n - n // 10]
    sm = [float(r[1]) for r in rows]; mem = [float(r[2]) for r in rows]; pw = [float(r[3]) for r in rows]; tp = [float(r[4]) for r in rows]
    reasons = {}
    for r in rows: reasons[r[6].strip()] = reasons.get(r[6].strip(), 0) + 1
    print(f'{t}: samples {len(rows)} sm_clock median {st.median(sm):.0f} min {min(sm):.0f} mem_clock {st.median(mem):.0f} power median {st.median(pw):.0f} W max {max(pw):.0f} temp {st.median(tp):.0f} reasons {reasons}')
    a = open(f'{R}/ck_{t}/thr_before.txt').read().split('\n'); b = open(f'{R}/ck_{t}/thr_after.txt').read().split('\n')
    for x, y in zip(a, b):
        if ':' in x and x.split(':')[0].strip() and x.split(':')[1].strip() != y.split(':')[1].strip(): print('   counter', x.split(':')[0].strip(), x.split(':')[1].strip(), '->', y.split(':')[1].strip())
PY2
echo CK_DONE >> $T/CK.txt
