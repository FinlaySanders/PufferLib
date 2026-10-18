#!/bin/bash
K=/puffertank/experiments/nethack-s1-kernel-20261016; W=$K/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; LOG=$W/LOG.txt
until grep -q XT_DONE $LOG && grep -q VCS2_ORACLE_DONE $LOG; do sleep 10; done
P="$W/patch_k4c.py $W/patch_fl.py $W/patch_mb2.py $W/patch_hd.py $W/patch_fe.py $W/patch_em.py $W/patch_gs.py $W/patch_ds2.py $W/patch_ns2.py $W/patch_dc.py"
s=$(grep 'SUMMARY best4:' $LOG | tail -1)
keep=$(python3 - "$s" <<'PY'
import re, sys
s = sys.argv[1]; g = lambda k: float(re.search(k + r' [\d,]+ -> [\d,]+ ([+-][\d.]+)%', s).group(1)) if re.search(k, s) else None
p, e, b = g('P mature'), g('E mature'), g('box')
print(1 if p is not None and p > 0 and e > -0.2 and (b is None or b > 0) else 0)
PY
)
if [ "$keep" = 1 ]; then P="$P $W/patch_xt.py"; REF=xt; BL=$N/pk_best4/build; echo "[$(date -u +%T)] best4 kept by rule: vcs2 goes on best4" >> $LOG
else REF=nd; BL=$N/pk_best3/build; echo "[$(date -u +%T)] best4 not kept by rule: vcs2 goes on best3" >> $LOG; fi
$W/pkprof.sh base $BL
o=$(grep 'VCS2 oracle' $LOG | tail -1)
if ! echo "$o" | grep -q 'VCS2_ORACLE=0 VCS_ORACLE=0 K4_ORACLE=0 obs=7a111519e889cf75'; then echo "[$(date -u +%T)] vcs2 oracle not clean: not timed" >> $LOG; echo VCS2_CHAIN_DONE >> $LOG; exit 0; fi
echo "[$(date -u +%T)] PREDICT vt = vcs2 + tm (vcs2: 15 bitmap could-see entries, census K16 view_from runs -32%, ~-1.4K instr/step; tm: nh_timeout prop loop skipped when no TIMEOUT bits, 7.3 calls/step x ~340 instr): instr -1.0..-1.5%, P +0.6..+1.3%" >> $LOG
$K/gold/prescreen.sh vt $REF $P $W/patch_vcs2.py $W/patch_tm.py
r=$(tail -1 $K/gold/PRESCREEN.txt); echo "[$(date -u +%T)] $r" >> $LOG
pct=$(echo "$r" | grep -oE '\(([+-][0-9.]+)%\)' | tr -d '()%+')
if python3 -c "import sys; sys.exit(0 if float('$pct') <= -0.3 else 1)"; then
  cd $W && BASELIB=$BL PATCHES="$P $W/patch_vcs2.py $W/patch_tm.py" ./run5.sh best5
else echo "[$(date -u +%T)] vt below the 0.3% instruction bar: not timed" >> $LOG; fi
echo VCS2_CHAIN_DONE >> $LOG
