#!/bin/bash
# exact pre-screen of a candidate: -g PGO twin + callgrind (no perf), instructions per agent step vs a reference profile
# usage: prescreen.sh <tag> <reference tag> <patch>...   (reference = an existing gold/<tag>/cg.out)
K=/puffertank/experiments/nethack-s1-kernel-20261016; T=$1; R=$2; shift 2
$K/gold/profile.sh $T "$@" > /dev/null 2>&1
tot() { callgrind_annotate $K/gold/$1/cg.out 2>/dev/null | grep "PROGRAM TOTALS" | awk '{gsub(",","",$1); print $1}'; }
a=$(tot $R); b=$(tot $T)
python3 -c "a=$a; b=$b; s=64*512; print(f'PRESCREEN $T vs $R: {a/s:,.0f} -> {b/s:,.0f} instr/step ({100*(b/a-1):+.2f}%)')" | tee -a $K/gold/PRESCREEN.txt
