#!/bin/bash
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; LOG=$W/LOG.txt
until grep -q C7_DECIDED $LOG; do sleep 20; done
B=$(grep 'C7_DECIDED' $LOG | tail -1 | grep -oE 'pk_c[67]'); S="unfo k4c fl mb2 hd em gs ds2 ns2 dc xt vcs2 tm"; [ "$B" = pk_c7 ] && S="$S fo2"
echo "[$(date -u +%T)] PREDICT k1 (set_apparxy found_you stores x2, caster bit first; on $B): instr -0.8..-1.2%, P +0.5..+1.0%" >> $LOG
$W/kround.sh k1 $B $S k1
