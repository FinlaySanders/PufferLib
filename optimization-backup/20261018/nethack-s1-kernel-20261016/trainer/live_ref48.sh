#!/bin/bash
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer
until grep -q 'DONE lv_pk_best5' $T/live_bisect.log; do sleep 10; done
cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $T/live_ref48.json > $T/live_ref48.log 2>&1
python3 - > $T/LIVE_BISECT.txt <<'PY'
import re
def ep(t):
    try: s = open(f'/puffertank/experiments/nethack-24h-20261009/runs/{t}/run.log', errors='replace').read()
    except OSError: return {}
    return {int(m.group(1)): m.group(2) for m in re.finditer(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)}
ref = ep('lv_landed_48'); print('reference lv_landed_48 epochs', len(ref))
for e in ['pw_h999pt','pk_k4','pk_k4cfl','pk_k4cflmb2','pk_k4cflmb2hd','pk_k4cflmb2hdfe','pk_best1','pk_best2','pk_best3','pk_best4','pk_best5']:
    x = ep(f'lv_{e}'); d = [k for k in sorted(x) if ref.get(k) != x[k]]
    print(f'{e:18s} epochs {len(x):3d}  first diff {d[0] if d else "none"}')
PY
echo LIVE_BISECT_DONE >> $T/LIVE_BISECT.txt
