#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; R=/puffertank/experiments/nethack-24h-20261009/runs; SRC=/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/w64.sh
B=/puffertank/experiments/nethack-scheduler-20261012/trainer/binaries/sched_v34
run() { tag=v36_$1; S=$T/run_$tag.sh
  sed -e "s#/puffertank/experiments/nethack-24h-20261009/binaries/sched_v22 train --headless#$B train --headless#" -e "s#PUF_SCHED_ZERO_COPY=2#PUF_SCHED_ZERO_COPY=3#" -e "s#PUF_MUON_LANES=4#PUF_MUON_LANES=4 $2#" -e "s#--vec.num_buffers=4#--vec.num_buffers=${3:-4}#" $SRC > $S
  [ -n "$4" ] && sed -i "s#$4##" $S; chmod +x $S
  rm -rf "${R:?}/${tag:?}"; timeout 900 $S "$R/$tag" 2>/dev/null; L=$R/$tag/run.log
  python3 - $L $1 >> $T/V36.txt <<'PY'
import re, sys, statistics as st
s = open(sys.argv[1], errors='replace').read().replace('\r', '\n')
v = [float(x) for x in re.findall(r'SPS\s+([\d.]+)K', s)]; v = v[len(v)//2:]
a = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open('/puffertank/experiments/nethack-24h-20261009/runs/full_lg_w64d_r1/run.log', errors='replace').read()))
b = dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)); d = [k for k in a if b.get(k) != a[k]]
ep = [float(x) for x in re.findall(r'PERF_EPOCH epoch=\d+ steps=\d+ seconds=([\d.]+)', s)]; ep = ep[len(ep)//2:]
st_ = [l for l in s.split('\n') if l.startswith('SCHED_STATS')][-1:]
fw = re.search(r'forwards=(\d+).*?rows_per_forward=([\d.]+)', st_[0]) if st_ else None
print(f'{sys.argv[2]}: SPS {st.median(v):.1f}K epoch {1e3*st.median(ep):.1f} ms hashes {len(b)}/{len(a)} first diff {min(d, key=int) if d else "none"}' + (f' forwards {fw.group(1)} rows/fwd {fw.group(2)}' if fw else ''))
for k in ("SCHED_WORKERS", "SCHED_STEPCOST", "SCHED_GAME", "SCHED_IDLEBINS"):
    for l in [l for l in s.split('\n') if l.startswith(k)][-1:]: print('   ' + l.split(' ', 2)[2])
PY
}
C="PUF_SCHED_LF=1 PUF_SCHED_LAG_K=1.5 PUF_SCHED_FWD_POLL=1 PUF_SCHED_SLOT_WAIT=tpause PUF_SCHED_WINDOW_US=300 PUF_SCHED_STAGE_NT=1"
run nsk4 "$C NH_NO_SPLITK=1" 4
run nsk8 "$C NH_NO_SPLITK=1" 8
run nsk16 "$C NH_NO_SPLITK=1" 16
python3 - >> $T/V36.txt <<'PY'
import re
R = '/puffertank/experiments/nethack-24h-20261009/runs'
def h(t): return dict(re.findall(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', open(f'{R}/{t}/run.log', errors='replace').read()))
a, b, c = h('v36_nsk4'), h('v36_nsk8'), h('v36_nsk16')
print('no-split-K: nb4 vs nb8 diffs', sum(a[k] != b.get(k) for k in a), '| nb4 vs nb16 diffs', sum(a[k] != c.get(k) for k in a), 'of', len(a))
PY
echo V36_DONE >> $T/V36.txt
