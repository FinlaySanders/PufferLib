#!/bin/bash
K=/puffertank/experiments/nethack-s1-kernel-20261016; W=$K/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; LOG=$W/LOG.txt
until grep -q ND_DONE $LOG; do sleep 10; done
P="$W/patch_k4c.py $W/patch_fl.py $W/patch_mb2.py $W/patch_hd.py $W/patch_fe.py $W/patch_em.py $W/patch_gs.py $W/patch_ds2.py"
s=$(grep 'SUMMARY best3:' $LOG | tail -1)
keep=$(python3 - "$s" <<'PY'
import re, sys
s = sys.argv[1]; g = lambda k: float(re.search(k + r' [\d,]+ -> [\d,]+ ([+-][\d.]+)%', s).group(1)) if re.search(k, s) else None
p, e, b = g('P mature'), g('E mature'), g('box')
print(1 if p is not None and p > 0 and e > -0.2 and (b is None or b > 0) else 0)
PY
)
if [ "$keep" = 1 ]; then P="$P $W/patch_ns2.py $W/patch_dc.py"; REF=nd; BL=$N/pk_best3/build; echo "[$(date -u +%T)] best3 kept by rule (P>0, E>-0.2, box>0): xt goes on best3" >> $LOG
else REF=best2; BL=$N/pk_best2/build; echo "[$(date -u +%T)] best3 not kept by rule: xt goes on best2" >> $LOG; fi
echo "[$(date -u +%T)] PREDICT xt (window kernel takes boulder/garlic/trap windows; 6.1 fallback mfndpos calls/step at 943 instr, ~88% convertible): instr -1.2..-1.8%, P +0.8..+1.5%" >> $LOG
$K/gold/prescreen.sh xt $REF $P $W/patch_xt.py
r=$(tail -1 $K/gold/PRESCREEN.txt); echo "[$(date -u +%T)] $r" >> $LOG
pct=$(echo "$r" | grep -oE '\(([+-][0-9.]+)%\)' | tr -d '()%+')
if python3 -c "import sys; sys.exit(0 if float('$pct') <= -0.3 else 1)"; then
  cd $W && BASELIB=$BL PATCHES="$P $W/patch_xt.py" ./run4.sh best4
else echo "[$(date -u +%T)] xt below the 0.3% instruction bar: not timed" >> $LOG; fi
echo XT_DONE >> $LOG
