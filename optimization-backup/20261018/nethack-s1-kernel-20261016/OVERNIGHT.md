# Overnight loop 2026-10-16 23:00 -> 2026-10-17 09:00 (user: "put yourself in a loop working on whatever you think is best")

State log: port/LOG.txt (every decision gets one line there). Morning summary: MORNING_REPORT.md.

## Rules (every wake-up)
- Exactness first: no result counts unless the engine passes the replay gates AND the live gate (port/run7.sh: 3 seeds x 150 epochs,
  per-epoch obs hashes equal to landed: tb_landed_w512_r1 / ls902_landed / ls903_landed).
- Never overlap a timing run (A/B, box, trainer SPS) with other CPU or GPU work; builds, censuses and callgrind only between timing.
- Kill by PID only; never edit a running script (copy to a new name); no pushes, no in-repo trainer edits (pufferl.py etc.).
- Box claims only from the 18 s protocol (8192 measured steps, >= 3 alternated reps).
- Each wake-up: read LOG.txt tail, act on the newest finished stage, queue the next stage, schedule the next wake-up.

## Stages and decision rules
1. C6_DONE (c6 = tree minus fo + k4c fl mb2 hd em gs ds2 ns2 dc xt vcs2 tm). If "LIVE c6 vs landed" shows a diff on any seed:
   bisect c6's later patches with 150-epoch live runs (prefixes ending at ds2, ns2+dc, xt, vcs2+tm) before anything else.
2. MEASURE_C6_DONE (automatic if live-exact): engine c6 vs landed P/E/box + PufferLib 5.0 trainer 5.1M/1.1M x 2048 agents.
3. MAIN WORK (user 23:05: "just focus on making things fast ... I want an optimal monster kernel"): the whole-turn monster
   kernel (KERNEL_V2.md), aiming at the floor, not a marginal cut. Steps: (a) instruction/branch floor of an in-shape turn from
   the trace (what the draws and state writes require); (b) trace corpus of in-shape turns (mature corpus + live corpus);
   (c) offline kernel + bench, bit-exact on the trace, iterate toward the floor; (d) port behind a flag, CG shadow oracle, run7.sh
   (replay gates + live gate), timing. Kernel work takes priority over everything below whenever the machine is free.
4. Side tasks between kernel steps (automatic chain): live corpus -> replay check -> fo/fe divergence step (DIV_DONE). Fix fo/fe
   only if the cause is quick to find; otherwise leave them out. Add the live corpus to the replay gates once it reproduces.
5. Small exact items only as filler: blstats gold counted once; packer sweep 2.
6. No 1B run (user, 23:05).
7. 08:00: MORNING_REPORT.md: what is exact, measured numbers (engine + trainer vs landed and PufferLib 5.0), what failed, next steps.
