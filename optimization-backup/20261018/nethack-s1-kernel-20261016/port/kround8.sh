#!/bin/bash
# kernel round: kround.sh <tag> <base engine dir name> <patch tags...>  -> run7.sh (gates + live gate + timing vs base)
W=/puffertank/experiments/nethack-s1-kernel-20261016/port; N=/puffertank/experiments/nethack-engine-lines-20261014/engines; LOG=$W/LOG.txt
T=$1; B=$2; shift 2; P=""; for x in "$@"; do P="$P $W/patch_$x.py"; done
cd $W && BASELIB=$N/$B/build PATCHES="$P" ./run8.sh $T
echo "KROUND_DONE $T" >> $LOG
