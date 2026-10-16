#!/bin/bash
while ! grep -q ALLCORE_DONE /puffertank/experiments/nethack-headroom-20261015/allcore.log 2>/dev/null; do sleep 10; done
nohup /puffertank/experiments/nethack-monster-turn-plan-20261014/stage_v23e.sh > /dev/null 2>&1 &
sleep 2
nohup /puffertank/experiments/nethack-monster-turn-plan-20261014/stage_v23f.sh > /dev/null 2>&1 &
