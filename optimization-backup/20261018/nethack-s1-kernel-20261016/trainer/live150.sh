#!/bin/bash
# live-digest bisection at the 150-epoch schedule: per-epoch obs hashes vs the landed run tb_landed_w512_r1 (digest 31e2e3deae720ef4)
T=/puffertank/experiments/nethack-s1-kernel-20261016/trainer; J=$1
cd /puffertank/experiments/nethack-24h-20261009 && python3 campaign_ablate.py $T/$J.json > $T/$J.log 2>&1
python3 - $T/$J.json >> $T/LIVE150.txt <<'PY'
import re, sys, json
def ep(t):
    try: s = open(f'/puffertank/experiments/nethack-24h-20261009/runs/{t}/run.log', errors='replace').read()
    except OSError: return {}
    return {int(m.group(1)): m.group(2) for m in re.finditer(r'LIVE_PROOF epoch=(\d+) obs=([0-9a-f]+)', s)}
ref = ep("tb_landed_w512_r1"); base = ep("l150_pw_h999pt")
for j in json.load(open(sys.argv[1])):
    x = ep(j['label']); d = [k for k in sorted(x) if ref.get(k) != x[k]]
    db = [k for k in sorted(x) if base.get(k) != x[k]]; print(f"{j['label']:22s} epochs {len(x):3d}  first diff vs landed {d[0] if d else 'none'}  vs pw_h999pt {db[0] if db else 'none'}")
PY
echo "LIVE150_DONE $J" >> $T/LIVE150.txt
