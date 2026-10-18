---
name: drone-upstream-sweep-20261015
description: "1200-run upstream drone sweep (PufferAI 5.0 @ ea7f9893, no local changes) running on the puffertank 4090; where the per-run inis land, how it was launched, and that both Vast boxes were unreachable"
metadata:
  node_type: memory
  type: project
  originSessionId: 6445c370-8cc3-4880-b660-5f83a21b200b
  modified: 2026-10-15T00:44:36.216Z
---

User request (2026-10-15 00:40, after the NetHack engine round): "run a 1200 run drone sweep for upstream drone … not include any local
changes … make sure the inis are being saved so we can use them for visualisation."

Setup: clean git worktree `/puffertank/drone-upstream` detached at `upstream/5.0` = ea7f9893 (PufferAI/PufferLib; its ocean/drone,
config/drone.ini and src are byte-identical to this branch's COMMITTED state — the only local drone changes were the uncommitted
dronelib.h/physics.h/render.h edits, which the worktree excludes). raylib dir symlinked in. Binary built there with
`./build.sh drone puffer_drone`. Sweep directory (host-visible as ~/puffertank/drone_sweep_20261015):
`/puffertank/docker/drone_sweep_20261015/` = unmodified config/{default.ini,drone.ini} copies, puffer_drone, resources symlink,
`logs/drone/sweep_<ms>_<nnnn>.ini` (one per run: full sampled config + appended [metrics] learning-curve bin means; written by the train
child at pufferl.cu:3279 / 3374), launcher run_sweep.sh + launch.log, sweep_<stamp>.log (one "sweep run=" line per completed run).
Upstream sweep settings as-is: max_runs 1200, metric perf (drone.ini), downsample 5, early_stop_quantile 0.3, gpus -1 (= the single
4090 here → one trial at a time; the driver's parallelism is sweep.gpus/train.gpus). ETA ≈ 10-20 h serial on this box.

Both Vast boxes (`ssh drone` 211.72.13.201:41409, `ssh vast` 8.17.147.152) refused connections on 2026-10-15 — instances gone; the
sweep dir is self-contained (binary + config) and can be copied to a rented box unchanged (set sweep.gpus or CUDA_VISIBLE_DEVICES).

**Why:** the user wants a pristine upstream baseline sweep whose inis feed the constellation visualisation.
**How to apply:** status = `ls /puffertank/docker/drone_sweep_20261015/logs/drone | wc -l` and `grep -c "sweep run=" .../sweep_*.log`;
never co-schedule GPU work on the box while it runs ([[drone-8gpu-box]] landmine: cudaGraphLaunch aborts). See [[vast-8gpu-box]].
