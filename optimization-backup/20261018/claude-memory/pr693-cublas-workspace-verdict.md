---
name: pr693-cublas-workspace-verdict
description: PR 693 (per-stream cuBLAS workspace) merge verdict and test evidence — deterministic NetHack at the shipped config, bit-identical to upstream elsewhere, +56% SPS at horizon 512 x 4 buffers
metadata:
  type: project
---

2026-10-13: PR PufferAI/PufferLib#693 (branch cublas @ 3719caaa, base 5.0 @ 6ffa5b10) tested in clean worktrees /puffertank/pr693 (PR) and
/puffertank/pr693-base (upstream), built with the repo's build.sh (engine e7f6568). Verdict: GOOD TO MERGE. Evidence: NetHack shipped config
(h512, 4 buffers, async) base nondeterministic → PR deterministic; PR bit-identical to upstream wherever upstream is deterministic (gate, 1-buffer,
h128, 8 envs x2 at 10M, breakout 300M both backends, pong 50M); no new asserts/crashes; +56% SPS at the shipped config, +41% at 4 buffers sync, equal
elsewhere. Code review: every GEMM stream registered on its thread before capture, misses assert (asserts stay on), trainer lifetimes sequential,
sweeps fork; pre-existing: never-freed handles (smaller leak now), tests/profile_kernels.cu unbuildable on base too, inline eval OOM at the shipped
NetHack config on 24 GB. 4 MB workspace = cuBLAS default on pre-Hopper (why it matches upstream numerics); Hopper default is 32 MB → suggest
arch-dependent size; a 32 MB variant's hash comparison is in experiments/pr693-stability-20261013/REPORT.md.
**Why:** the user wanted proof that the PR breaks nothing and restores determinism before merging upstream.
**How to apply:** quote the numbers from REPORT.md; the PR body should state the mechanism (SetStream reset → shared workspace race) and the +56%.
Related: [[nethack-determinism-gate]], [[cublas-stream-workspace]].
