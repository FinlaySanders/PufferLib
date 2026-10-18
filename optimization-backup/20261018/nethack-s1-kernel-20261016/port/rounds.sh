#!/bin/bash
# kernel rounds runner: after k1, run each line of ROUNDS.txt ("<tag> <patch tags...>") on the current best exact engine (BEST.env:
# BEST_ENGINE, BEST_PATCHES) through run8.sh (gates + live gate + timing incl. 18 s box); keep if P > 0, E > -0.2, box > -0.3
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt; N=/puffertank/experiments/nethack-engine-lines-20261014/engines
keep() { python3 - "$(grep "SUMMARY $1:" $LOG | tail -1)" <<'PY'
import re, sys
s = sys.argv[1]; g = lambda k: float(re.search(k + r' [\d,]+ -> [\d,]+ ([+-][\d.]+)%', s).group(1)) if re.search(k + r' [\d,]+ ->', s) else None
p, e, b = g('P mature'), g('E mature'), g('box')
print(1 if p is not None and p > 0 and (e is None or e > -0.2) and (b is None or b > -0.3) else 0)
PY
}
until grep -q 'KROUND_DONE k1' $LOG; do sleep 20; done
B=$(grep 'C7_DECIDED' $LOG | tail -1 | grep -oE 'pk_c[67]'); BP="unfo k4c fl mb2 hd em gs ds2 ns2 dc xt vcs2 tm"; [ "$B" = pk_c7 ] && BP="$BP fo2"
if grep -q 'PORT_DONE k1' $LOG && [ "$(keep k1)" = 1 ]; then B=pk_k1; BP="$BP k1"; echo "[$(date -u +%T)] k1 KEPT: best = pk_k1" >> $LOG; else echo "[$(date -u +%T)] k1 not kept" >> $LOG; fi
printf 'BEST_ENGINE=%s\nBEST_PATCHES="%s"\n' $B "$BP" > $W/BEST.env
i=1
while true; do
  line=$(sed -n "${i}p" $W/ROUNDS.txt 2>/dev/null)
  if [ -z "$line" ]; then grep -q ROUNDS_STOP $W/ROUNDS.txt 2>/dev/null && break; sleep 30; continue; fi
  [ "$line" = ROUNDS_STOP ] && break
  set -- $line; T=$1; shift; . $W/BEST.env
  echo "[$(date -u +%T)] round $T on $BEST_ENGINE: $*" >> $LOG
  cd $W && BASELIB=$N/$BEST_ENGINE/build PATCHES="$(for x in $BEST_PATCHES $*; do echo -n "$W/patch_$x.py "; done)" ./run8.sh $T
  if grep -q "PORT_DONE $T" $LOG && [ "$(keep $T)" = 1 ]; then
    printf 'BEST_ENGINE=pk_%s\nBEST_PATCHES="%s"\n' $T "$BEST_PATCHES $*" > $W/BEST.env; echo "[$(date -u +%T)] $T KEPT: best = pk_$T" >> $LOG
  else echo "[$(date -u +%T)] $T not kept (best stays $BEST_ENGINE)" >> $LOG; fi
  echo "KROUND_DONE $T" >> $LOG; i=$((i+1))
done
echo ROUNDS_DONE >> $LOG
