---
name: strategy-before-small-wins
description: "before (and periodically during) an optimisation loop, recap ceilings, target config and binding constraint; don't scrape few-% wins on an unconfirmed strategy"
metadata:
  node_type: memory
  type: feedback
  originSessionId: 6445c370-8cc3-4880-b660-5f83a21b200b
  modified: 2026-10-17T14:14:40.456Z
---

Before grinding exact few-percent wins, state the high-level picture: which model size/config the number is for, the ceiling of each resource (CPU env, GPU training, GPU inference, hardware), what is binding now, and whether the target is reachable on this box at all.

**Why:** 2026-10-17 the user stopped a run of +0.3-4% scheduler wins at 625K (1.1M params) to ask "is that on 5M?" and whether the strategy was optimal; the bottleneck had already moved to the shared GPU and 1M was not reachable on the single-4090 box with exact changes.

**How to apply:** always quote the config (params, agents, box) with an SPS number; when the binding constraint moves, stop and recap ceilings + options (hardware, exactness bar, hypers) with the user before continuing. Related: [[optimisation-loop-method]], [[nethack-2x-program]].
