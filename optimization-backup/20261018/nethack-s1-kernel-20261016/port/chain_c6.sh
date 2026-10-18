#!/bin/bash
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; LOG=$W/LOG.txt
echo "[$(date -u +%T)] c6 = kernel tree minus fo + k4c fl mb2 hd em gs ds2 ns2 dc xt vcs2 tm (no fe): port + live digest x3 seeds" >> $LOG
cd $W && BASELIB=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_best5/build PATCHES="$W/patch_unfo.py $W/patch_k4c.py $W/patch_fl.py $W/patch_mb2.py $W/patch_hd.py $W/patch_em.py $W/patch_gs.py $W/patch_ds2.py $W/patch_ns2.py $W/patch_dc.py $W/patch_xt.py $W/patch_vcs2.py $W/patch_tm.py" ./run6.sh c6
grep -q 'PORT_DONE c6' $LOG || { echo "[$(date -u +%T)] c6 port did not finish: live digest skipped" >> $LOG; echo C6_DONE >> $LOG; exit 1; }
cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $T/live_c6.json > $T/live_c6.log 2>&1
python3 - >> $LOG <<'PY'
import re
def ep(t):
    try: s = open(f'/puffertank/experiments/nethack-24h-20261009/runs/{t}/run.log', errors='replace').read()
    except OSError: return {}
    return {int(m.group(1)): m.group(2) for m in re.finditer(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)}
out = []
for seed, ref in ((901, 'tb_landed_w512_r1'), (902, 'ls902_landed'), (903, 'ls903_landed')):
    a, b = ep(ref), ep(f'ls{seed}_c6'); d = [k for k in sorted(b) if a.get(k) != b[k]]
    out.append(f'seed {seed}: {len(b)} epochs, first diff {d[0] if d else "none"}')
print('LIVE c6 vs landed (150 epochs): ' + '; '.join(out))
PY
echo C6_DONE >> $LOG
