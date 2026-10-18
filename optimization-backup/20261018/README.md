# 2026-10-18 backup

Everything changed since the 10-16 08:09 backup (preserve_20261018.py; every copy sha256-checked).

- `<campaign>/`: documents, scripts, results and logs (text, <= 2 MB, generated run_*.sh skipped) from nethack-24h, compact-state
  checks, engine-lines, headroom, phase-batch, s1-kernel (MORNING_REPORT, port/LOG.txt, overnight/MORNING.md, ledger, memmap,
  handoff/sched_overnight_20261018.patch), s2-packer, s2-sweep, scheduler, v50-mature (5.0 comparison, INVESTIGATION.md).
- `engine-patches/`: every experiment engine source tree as a patch against fast-nle backup 1c0656e47 (92 engines).
- `engine-pk_lg/`: PGO profiles, manifest, compile commands and build_pgo.py for pk_lg; its source is fast-nle backup b0ae5b525.
- `trainer-source_cs/`: the full overnight trainer source (sched_v78e/v79s lineage), text files only.
- `weights/fz_mature/`: the mature 1.1M weights used by the champion replay bench (PUF_PERF_START_WEIGHTS).
- `claude-memory/`: memory notes as of 10-18.
- `repo-live/`: a8ad6448 (original cuBLAS workspace fix, on no remote) as a format-patch; pr693-ws32 uncommitted diff.

Not upstream (too large for git, on the box only): action corpora experiments/nethack-s1-kernel-20261016/champcorpus (2.5 GB)
and livecorpus (751 MB), run directories, trainer and engine binaries (rebuild from the sources above).
