#!/bin/bash
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; K=/puffertank/experiments/nethack-s1-kernel-20261016
until grep -q 'PORT_DONE c6' $W/LOG.txt; do sleep 10; done
$K/gold/cg_only.sh c6 $W/patch_unfo.py $W/patch_k4c.py $W/patch_fl.py $W/patch_mb2.py $W/patch_hd.py $W/patch_em.py $W/patch_gs.py $W/patch_ds2.py $W/patch_ns2.py $W/patch_dc.py $W/patch_xt.py $W/patch_vcs2.py $W/patch_tm.py
echo "[$(date -u +%T)] gold c6 callgrind profile done (kernel floor analysis input)" >> $W/LOG.txt
