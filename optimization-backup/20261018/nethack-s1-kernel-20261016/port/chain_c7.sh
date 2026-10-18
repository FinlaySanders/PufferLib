#!/bin/bash
# after c6's live verification: c7 = c6 + fo2 through run7.sh (gates + live gate, timed vs c6); then measure the best exact engine
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt; N=/puffertank/experiments/nethack-engine-lines-20261014/engines
until grep -q C6_DONE $LOG; do sleep 20; done
if ! grep 'LIVE c6 vs landed' $LOG | tail -1 | grep -q 'seed 901: 150 epochs, first diff none; seed 902: 150 epochs, first diff none; seed 903: 150 epochs, first diff none'; then
  echo "[$(date -u +%T)] c6 NOT live-exact: c7 and measurement held; bisect c6 (OVERNIGHT stage 1)" >> $LOG; exit 0; fi
P6="$W/patch_unfo.py $W/patch_k4c.py $W/patch_fl.py $W/patch_mb2.py $W/patch_hd.py $W/patch_em.py $W/patch_gs.py $W/patch_ds2.py $W/patch_ns2.py $W/patch_dc.py $W/patch_xt.py $W/patch_vcs2.py $W/patch_tm.py"
echo "[$(date -u +%T)] PREDICT c7 = c6 + fo2 (fo with the current form): live-exact if the stale form was fo's bug; P +0.8..+1.2% (fo measured +1.09)" >> $LOG
cd $W && BASELIB=$N/pk_c6/build PATCHES="$P6 $W/patch_fo2.py" ./run7.sh c7
E=pk_c6; s=$(grep 'SUMMARY c7:' $LOG | tail -1)
if grep -q 'PORT_DONE c7' $LOG && python3 -c "import re,sys; s=sys.argv[1]; m=re.search(r'P mature [\d,]+ -> [\d,]+ ([+-][\d.]+)%', s); sys.exit(0 if m and float(m.group(1)) > 0 else 1)" "$s"; then E=pk_c7; fi
echo "[$(date -u +%T)] C7_DECIDED: measuring $E" >> $LOG
$W/measure_best.sh $E
