#!/bin/bash
# Record the score champion (fixed/s3004, 1B, score 10.9K) playing frozen: 4 buffers x 128 games, 120 epochs x 512 steps = 61,440 frames per game.
# Same build, config and env exports as the champion run; engine pk_lg (bit-exact with the champion's engine) to match the 1.1M replays.
C=/puffertank/experiments/nethack-s1-kernel-20261016/champcorpus
T=/puffertank/experiments/nethack-engine-scaling-20261010/trainer_cohort/source; BIN=/puffertank/experiments/nethack-24h-20261009/binaries/cohort_d8
W=/puffertank/docker/champion10_20261011/fixed/s3004/checkpoints/nethack/champ10f_s3004/0000000999817216.bin
eval "$(grep '^export' /puffertank/docker/champion10_20261011/run10.sh)"
export LD_LIBRARY_PATH=/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg/build
cd $T
PUF_PERF_LOADED_PROOF=$C/loaded.bin PUF_PERF_START_WEIGHTS=$W PUF_PERF_FREEZE=1 PUF_BATCH_REPLAY=1 PUF_ACTION_RECORD=$C/actions \
  $BIN train --headless --base.seed=901 --train.total_timesteps=31457280 --base.run_id=champrec --base.checkpoint_interval=0 \
  --base.checkpoint_dir=$C/checkpoints --base.log_dir=$C/logs > $C/record.log 2>&1
echo "rc=$?" >> $C/record.log
ls -la $C/actions >> $C/record.log
grep "^PERF_EPOCH" $C/record.log | awk 'NR%10==1' | cut -c1-160 >> $C/record.log
echo RECORD_DONE >> $C/record.log
