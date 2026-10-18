---
name: epyc-8gpu-box-20261015
description: Vast 8x4090 + 2x EPYC 7B12 box for NetHack CPU/GPU scaling (ssh -p 40243 root@136.36.169.232); mirrored /puffertank paths, what was shipped, setup gotchas, topology landmines in the trainer
metadata:
  type: reference
---

Box (user rented 2026-10-15): 8x RTX 4090, 2x EPYC 7B12 (128 cores / 256 threads, 2 NUMA nodes), 251 GB RAM, ONLY 32 GB disk, CUDA 13.0,
driver 580, gcc 13.3 + glibc 2.39 (= puffertank). ssh -p 40243 root@136.36.169.232 (-L 8080:localhost:8080). Vast banner on ssh, unprivileged.
Setup: /puffertank -> /workspace symlink; extract with `tar x -C /workspace --strip-components=1` (extracting through the symlink at / fails:
"Invalid cross-device link"). apt needed for builds: flex bison ccache libgl-dev libx11-dev libomp-18-dev.
Shipped at mirrored paths (hash-verified): scheduler trainer source + binaries/sched_v22 (088fadb4; box rebuild 87bbc30f builds clean),
engines mt2pgo/build/libnethack.so (3e4b8c0b = v1.9 kernel PGO) + profiles + fastnle_ade lib, mt2 source, nethack-24h harness
(run_scale.py, campaign_ablate.py; mature_batch.bin NOT shipped: only pipeline-bench kinds use it), followthrough command.json, dat-frozen,
actions corpus (1.3 GB, digest 69d1c3d9), fixwt4b_s705.bin, replay_sched6(+_C2), plan specs. /workspace/pufferlib = upstream ea7f9893 clone.
LANDMINES for scaling there: env_pool.h/env_sched.h pin workers only when PUF_POOL_WORKERS is 24 or 32 using the i9-14900K map (P 0,2..14,
E 16..31), slot threads to cpus 1,3,5,7, submitter to 9; PUF_SCHED_PWEIGHT assumes P/E cores; run_scale.py asserts NO compute app on ANY
GPU (blocks concurrent per-GPU runs) and mkdirs runs/<label> with exist_ok=False; its SPS formula hardcodes 262,144 steps/epoch.
See [[nethack-engine-scaling-program]], [[vast-8gpu-box]].
LANDMINES (2026-10-15 12:20): (1) ssh hangs at publickey auth through the stale VS Code agent socket — always use
`-o IdentityAgent=none -o IdentitiesOnly=yes -i /root/.ssh/id_ed25519`; piping a script into `ssh 'cat > f'` wrote 0 bytes, use a tar pipe.
(2) every NetHack game holds 1 open fd (+ ~2.4 mmaps): soft nofile 1024 segfaults anything >~1000 games at init (rc 139, empty log) —
`ulimit -n 1048576` (hard limit allows); max_map_count 65530 (sysctl, unchangeable) caps a process at ~27K games.
RESULTS 2026-10-15 (5M model, v1.9 PGO engine, recorded-action replay; details /workspace/scaling on the box):
- Env-side cap (native harness, 0 latency): 1.84M steps/s on 128 cores (14.4K/core), 974K one socket, SMT +0.3%; 8 separate 16-core
  processes 1.99M total; all 16-core groups equal (272-275K alone); 16,384 games/128 cores drops to 1.38M.
- Single GPU (fast protocol): GPU-bound ~570K at mb 65,536 (599K at mb 131,072), flat across 2,048-16,384 agents; mb 16,384 -> 380-390K;
  saturates at ~48 cores; MUST stay on the GPU's socket (128-core runs vary 357-539K run to run); 15M model ~316K at 100% GPU.
- Multi-GPU (DP build source_dp/puffer_dp: no PUF_PERF_LOAD, PUF_GPU_CPUS per-rank affinity, PUF_SPS_PRINT; benchmark build asserts
  world_size==1): per-GPU agents+minibatch (puffer semantics: only total_timesteps divides by gpus). 4096x128 mb65,536 per GPU:
  1x16c 332K, 2x16 585K, 4x16 (1 socket) 655K, 2x32 (1 socket) 688K, 1x64 464K, 2x64 834K, 4x32 1.316M (best), 8x16 1.224M; replicates +-1%.
  Most GPUs ~90%+ "util" (NCCL spin-waits) while 1-2 ranks sit at 40-70% = synchronous straggler coupling; NOT slow cores, other load or
  PCIe (all Gen4 x16, no P2P -> all-reduce via host). Cause of the lagging ranks still unexplained (needs per-rank epoch timing).
