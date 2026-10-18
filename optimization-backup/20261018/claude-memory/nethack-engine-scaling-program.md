---
name: nethack-engine-scaling-program
description: Engine program opened 2026-10-10 - make fast-nle per-step cost flat in game count; PROGRAM.md + footprint job in experiments/nethack-engine-scaling-20261010; step 2+ = hot/cold split + incremental scans after footprint
metadata:
  type: project
---

## 2026-10-14 MONSTER-TURN V2 KERNEL (mt2): +10.7%/step, bit-exact, in validation
Plan + ledger: /puffertank/experiments/nethack-monster-turn-plan-20261014/PLAN.md (read M1 COST MAP, EVENT CENSUS, KERNEL DECISIONS, M2 RESULT).
Dev tree engines/mt2/source (copy of the landed fastnle_ade source + apply_mt2_kernel.py); builds: build (plain, gate symlink
compact-state lines_mt2), build_cg (-DNH_MT2_CG: eligible-only callgrind toggle + event counters), build_trace (-DNH_MT2_TRACE +
trace_diff.sh <golden> localises the first differing decision). Patch vs landed engine: mt2_kernel_v1.patch (keep regenerating).
Facts: eligible = hostile, far (distmin > 9), unseen (no COULD_SEE), no special species/status/hero state → 58-68% of monster moves, 45% of
the step at 3,107 Ir/move; all RNG draws on that path are state functions → kernel is BIT-EXACT (same draws, same order), validated by the
existing gates (34 goldens + fuzz + status/interleaved/shuffled + 16,777,216-decision corpus hash: 0 diffs) — NOT the "different RNG
realisation" plan. Same-binary A/B (NH_MT2=0/1) rotation-16: 27,784 → 30,750 steps/s (+10.7%), obs hash identical; v1.1 (dochugw canspotmon gate, cbit[],
dead info[], inline distmin) +11.1%; LANDING-STYLE PGO (engines/mt2pgo vs fastnle_ade PGO): 31,214 → 34,188 = +9.5%, hash identical, PGO
gates 5/5; TRAINER A/B (ab_mt2.json, 5M/2048 fast protocol): +5.9% sched_v22, +4.8% sched_v12, live digest 31e2e3deae720ef4 EXACT.
User 19:25: live 1B seed deferred to the final landing — focus on optimisations. v1.2 (object search by box cells with per-object fobj
index nh_fidx [struct obj 88→96, asserts updated], door-aware windows) EXACT after a fix: +13.1% plain same-binary, +12.2% vs the landed
PGO engine (31,223 → 35,033). SLIP LESSON: quick gates (young goldens) passed a non-exact door-window rule; the 8-game rotation hash
(6 s, replay_sched6 8 1 4096 16384, old-path hash 948bc4a0d1ab2b7b) + trace_diff with window state found it in minutes (open doorway
with a scare scroll: door cells must keep pile/trap/gas bits). Per-slice switches NH_MT2_S3/S7 exist. Cumulative patch
mt2_kernel.patch; backup worktree commits dea0e769, 42171bae. v1.3 (peaceful + cached hero word) +14.3% rotation BUT corpus hash failed:
the cache was a process global shared across threads (rotation harness = 1 thread, corpus replay = 24 threads) → v1.3b per-env ctx field.
RULE: every new kernel global must be per-env (nh_ctx_gen.h) and the corpus hash is the only multi-thread gate — mandatory.
WHY-CENSUS (first failing clause, % of moves): asleep 12.5, HERO STATE 10.9 (Displaced 71% of those, Invis 26%, Upolyd 3%), near 7.6,
species 2.6 (unicorns 55%, dwarves 38%), status 2.1, shk 1.4, couldsee 0.8, fleeing 0.7 → v1.4 = Displaced/Invis via calling
set_apparxy() twice + Upolyd rn2(25) replicas (apply_mt2_v14.py). Whole-step map kernel-on: monster 65%, vision 6.8%, pack_obs 6.5%
(4.9% with the landed C2 header; harness replay_sched6 uses the BASE header), RNG 2.9% (mcalcmove draws), display ~4%, hero ~4%.
LADDER (plain same-binary, 128-game rotation): v1 +10.7 | v1.1 +11.1 | v1.2 +13.1 | v1.3b +14.6 | v1.4 +17.1 (all exact incl. corpus).
Backup commit 0389272c (optimization-backup/20261014/monster-turn-plan: PLAN.md, apply_mt2_*.py, mt2_kernel.patch cumulative vs the
landed fastnle_ade source, stage_k*.sh chains). stage_k12 = consolidation of v1.4 (PGO mt2pgo, landing A/B, E-core, trainer A/B,
live digest). USER DIRECTIVE 2026-10-14 20:58: env speed only — do not weigh trainer regimes/transfer (net SPS on this box is GPU-capped
except 5M/2048: kernel +5.2% sched/+6.1% pool; 5M/4096 now reaches the ~430K GPU cap; 15M flat). NEXT PROGRAMS: vision_recalc (6.8%),
near-monster kernel (~8%), bookkeeping (~8%), fast-path cached intent, packer (4.9%). 21:50 STATE: v1.5b vision exact skip (per-env
epoch nh_vis_epoch bumped by every writer of viz_clear/typ/lit/seenv-reset + direct viz_array writers; hero/light fingerprint;
NO-OP ORACLE in the CG build = snapshot/run/compare: 684,902 skips, 0 diffs on 128 games; the hero cell is redrawn on both paths so
exclude it from the glyph compare) validating in stage_k20, then v1.6 near kernel (distmin>=2 + could-see monsters; range-dependent
originals kept: distfleeck, find_defensive/misc<=36, wield+castmu verbatim, lined_up, should_see, hero/image cell → mfndpos fallback,
ALLOW_U/hero/image blocks verbatim; near = 8.6% of moves at 3,791 Ir = 9.9% of step). v1.5b validated EXACT (+1%). v1.6 needed two
fixes (v1.6c): (1) believed-position adjacency → use the ORIGINAL movement-phase condition/body verbatim (m_move→m_move_fast) + bribe block;
(2) stale inrange after the out-of-range shortcut → set inrange=nearby=scared=0. 8-game: hash restored, traces identical, +17.3% on that
set (v1.2 +12%). TRACE TOOLING: rng index at dochug entry / after m_move / dochugw exit brackets a draw mismatch in two runs. Chains:
(3) appr must come from LIVE mflee/mconf (distfleeck's monflee can set mflee inside the same dochug). v1.6d EXACT: +18.3% plain
same-binary (128 games), corpus 0 diffs. CONSOLIDATED 22:59: landing-style PGO +17.2% P-core (31,227 → 36,598) / +14.9% E-core vs
fastnle_ade, 80.5% of monster moves on the fast path, live digest exact, trainer 5M/2048 +7.3% (info). Backup commits up to c6ec30b4+.
PGO build engines/mt2pgo (nethack-engine-lines-20261014/engines/mt2pgo → mt2 source symlink). v1.7 minliquid gate +0.4% exact.
END OF DAY 2026-10-14: plain same-binary 27,792 → 33,692 (+21.2%) incl. vision skip; landing-style PGO +17.2% (v1.6d). REMAINING exact
levers are 1-2% each (packer after C2, bookkeeping, fast-path tail, adjacent-melee pre-chain, vision algorithm ≈2%); RNG freedom ≈3%
non-exact. NOT LANDED: patch + live 1B seed under gdb still pending (user deferred). LANDING-STYLE PGO +15.7% P-core / +14.7% E-core vs fastnle_ade (31,238 → 36,150), trainer +5.2% sched / +6.1% pool at
5M/2048, live digest exact; regime grid stage_k13 (ab_mt2v14_grid.json). Remaining exact levers each ~1-2% (near-monster mfndpos mask path, packer after C2, bookkeeping, fast-path tail);
big hard ones: vision 6.8%, display 4%, near-monster combat ~8%; RNG 3% non-exact. Landing still needs: patch onto the fast-nle backup
worktree + one live 1B seed under gdb (deferred by the user).
Design: per-column bitmaps special/pile/trap/gas/obj in struct nh_move_column (set by the existing single setters); plain 3x3 window (74.5%)
→ mask-built candidates; object search skipped when the 11x11 box has no object (29%); door/pile/trap windows fall back to mfndpos_masked;
door/pickup/hide blocks copied verbatim by brace matching. Event census: 76% have an adjacent monster, 19% zero candidates (packs queue in
corridors), door in window 17.6% = the next slice. Expect trainer transfer ~1/3 at 5M/2048 (C2 precedent +3.9% native → +1.3% trainer).
Pending (stage_k2/k3 logs): new-path eligible-only profile, trainer A/B ab_mt2.json + live digest 31e2e3deae720ef4, then live 1B seed under
gdb before landing (landing = patch onto the fast-nle backup worktree, same checklist as e038efa41).


Dir: /puffertank/experiments/nethack-engine-scaling-20261010 (PROGRAM.md = premise, steps, gates; footprint.sh + footprint_report.py = step 1). Step 1 = callgrind cache-sim on compact-state ./replay (needs >=512 games; callgrind START after warm), retained engine, warm 4096, measure 128, LL 36 MB (512-game share) vs LL 9 MB (2048 share; geometry must give power-of-2 sets, e.g. 9437184,9,64). Output FOOTPRINT.md: LL misses/step by subsystem + per-function diff. Decision rule in PROGRAM.md.

Premise: 2048 games 130.7 us/step interleaved vs 79.9 cache-hot, 78% of gap is data locality (compact-state full_gap report); scheduling fixes exhausted (cohorts -5..-38%, grouped 16x128 -8%). perf blocked by host perf_event_paranoid=4 (PMU present; host sysctl fix unblocks). Candidate loop: isolated engine copy from retained source -> compact-state check.py --quick (34 goldens/26 fuzz/status/interleaved/shuffled) -> full every-action hash -> ./replay native 512/2048 -> fast full-pipeline at 5M/512 + 15M/2048. Retain if native 2048 >= +2%, full >= +1%, 512 not worse.

STEP 1 RESULT (2026-10-10 12:52): FOOTPRINT.md. ~1,240 lines (79 KB) touched beyond L1 per step per game -> 512 games ~ L3 size, explains 512->1024 step + flat 2048->4096. LL misses/step 37 (512 share) -> 285 (2048 share). Spill: monster movement 28% (m_move/mfndpos_masked/movemon), obs export 22% (fill_obs row-dirty copies + pufferlib nethack_pack_obs full-grid obj_mem pass), misc 18%, inventory weight 6% (encumber_msg walks invent), floor objects 6% (nh_fobj_next), RNG 3% (ISAAC 4 KB state). ALREADY IN ENGINE (not candidates): monster occupancy masks in mfndpos, obj-presence tile bit, movement-first monst layout, dirty glyph rows. Step 1b line-level (-g twin engines/footprint_g, footprint_lines.sh -> FOOTPRINT_LINES.md) queued 12:56.

CANDIDATE A (13:50): incremental glyph export (engines/incexport2: dirty-row | pending-row copy, discoveries-gen full recopy, nle_glyph_dirty_rows export) + incremental packer (nethack.h pack_obs row bitmasks; harness_incpack, trainer_incpack). Gates PASS; native +1.8/+3.4% engine-only, +2.8/+4.1% with packer (512/2048), obs hash identical. Parked liquid/immutable patches are +1-2% each vs non-PGO control in full pipeline; PGO = +4.9%. incstack = incexport2+liquid+immutable: native +4.5%/+6.0% (512/2048). FULL PIPELINE candidate A: +3.6/+4.3% (5M/2048 engine-only/with packer), +3.5/+4.5% (15M/2048), flat at 15M/512. Trainer with packer = nethack-24h binaries/incpack_v38 (built from trainer_incpack/source with build_flags + -DPUF_MUON_OUTPLACE -lcuda). LANDMINES: cp -a copies symlinks (cpu-scaling/cpu/source -> comprehensive/source; I patched the shared tree once and restored it byte-exact); pgrep -f in waiters self-matches (use file markers); never run anything during native screens (one run lost 7%).

RESOLVED 15:00 (was: 504/16.7M decision hashes differ, [game][step] layout, 45 self-healing runs (<=176 steps) in 29 games -> stale-row bug in the incremental export is the prime suspect; attribution gate check.py incexport2 was running (compact-state/checks/incexport2.json). Fix = verify build comparing old full copy per fill. ROOT CAUSE: underfoot patch's terrain glyph left in the hero's previous cell (over traps) when its row isn't recopied; fix in engines/incexport3 (restore prev cell from glyph_at + report row); verify replay 0 mismatches. Landing engine = incstack2 (+liquid+immutable) -> incstack2_pgo; chain_e runs full gate, PGO, landing2 spec. LANDING (vs current PGO full stack): +6.4% (5M/2048), +5.7% (15M/2048), +0.2% (15M/512), pending the hash fix. 504 diffs ATTRIBUTED to incexport2 (export-only reproduces 504). Verify engine engines/incexport_verify logs INCEXPORT_MISMATCH. results in nethack-24h ablate_landing.results.json + REGIME_RESULTS.md. Stacked candidate full pipeline vs non-PGO control: +5.5/+6.1% (5M/2048), +5.0/+6.1% (15M/2048).

FINAL 15:30: incstack2 (incexport3 + liquid + immutable) passes quick gates AND full every-action gate (0/16.7M); incstack2_pgo built. LANDING vs current full stack: +6.6% (5M/2048), +5.8% (15M/2048), +0.2% (15M/512); CPU-only +16%/+12%. Handoff artifacts in experiments/nethack-engine-scaling-20261010/handoff/ (engine patch vs fork HEAD = whole uncommitted ladder + new work; small patch vs retained; env nethack.h packer patch vs live tree; PGO .so) + HANDOFF.md. Learning-quality A/B (paired seeds) still required before promotion.

LAYER 1 (heat re-annotation, engines/heat1): +0.8% native at 2048, LL misses -2.9%; keep. PREFETCH EXPERIMENT CLOSED NEGATIVE (-0.4..-0.8% all variants; step is miss-bound, prefetch competes with demand misses; owned-prefetch pool pipelining in harness_pf). Worker pinning: +2.6% native, but only +0.8%/+0.4% full pipeline (5M/15M at 2048; incpack_v39 PUF_CPU_AFFINITY=2) -> phase-config footnote, not a landing item. Remaining CPU levers = footprint (inventory weight cache, floor index incremental, monster inventory cache, RNG decision) and dependent-chain removal; L3 fit only to 1024 games.

**Why:** user goal = sweeps over agents/batch not held back by env speed; collection sets the floor in all but one regime.
**How to apply:** write step-2 candidates (hot/cold monster+level split, cached inventory weight, dirty-region vision/display/obs export) only after FOOTPRINT.md; never edit vendor/fast-nle in place. Related: [[nethack-throughput-campaign-2026-10]].

## 2026-10-10 evening: cache ladder on the CPU side
Principle that pays: convert per-step linked-list walks the footprint names into state maintained at the mutation sites (verify twin computes the old answer alongside, logs mismatches, replay the 16.7M-step corpus, then full every-action gate). Results vs previous stack member (native replay, 512 / 2048 agents): invwt inventory-weight cache +2.8% / +1.1% (KEPT, full gate 0 diffs); mload monster-load cache -1.1% / flat (DROPPED: curr_mon_load was never in the footprint; only convert walks the footprint names); fobj2 incremental floor-object index +0.5% / +1.9% (full gate pending at time of writing). Generators: make_mload.py, make_fobj2.py in the program dir; chain_k2.sh pattern = build pair → verify replay → quick gates → native_screen2 ABBA → full gate ∥ footprint_lines2.sh → footprint_arm → compare.
Context for "did we try the max": compact-state campaign (Oct 8-9) did piecemeal layout compaction (monster 64B split flat, grids/tiles/floor-metadata parked at ±1%); its MOVEMENT_ARCHITECTURE.md (design data around the movement query) is NOT implemented; measured locality ceiling = burst16 +21% @512 / +67% @2048 (locality_recheck_20261009).
Landmines: replay harness needs NETHACKDIR (not HACKDIR); gen_ctx.py rewrites all include/nh_ctx_files/*.h (fine); struct monst size asserts live in mon_save.h, save.c, restore.c; never run builds/copies during a native screen (32 workers = 32 cores).

## 2026-10-10 night: ladder verdicts
fobj2 KEPT (full gate 0 diffs, +0.5%/+1.9% native, LL −9.2%). misc1 (hidden_gold/deepest/leash caches behind nh_invgen) gate 0 diffs, LL −15.3% but native only +1.2%/+0.4% → re-screened (misc1b). mbits (per-monster carried-otyp filter) DROPPED: verified clean, flat both regimes although 7 LL lines/step in the footprint. mload DROPPED earlier (flat). LESSON: simulated LL misses no longer predict native gains 1:1 once the big walks are gone; the remaining misses are overlapped by the hardware. Judge candidates by the ABBA clock, use the footprint only to pick targets. kbits (discovery bitset for export reads) built on misc1, chain_o.sh.
Stack after tonight: incstack2 → heat1 → invwt → fobj2 (→ misc1/kbits pending). Handoff patches: handoff/engine_fobj2stack_vs_{fork_HEAD,retained,incstack2}.patch.
LANDMINE: pkill -f with a bracket pattern still self-kills if the SAME command later mentions the plain name (e.g. in a pgrep); run pkill alone.
Line-report parser: callgrind_annotate prints regions with "-- line N ---" markers; footprint_lines.py now resets at markers (earlier line numbers were shifted; text column was always right).

## 2026-10-10 ~21:00: CACHE LADDER CLOSED
Final stack incstack2 → heat1 → invwt → fobj2 → misc1 (engines/misc1; PGO build engines/misc1_pgo via build_pgo.py). kbits dropped (−0.8% @512 / +0.7% @2048 trade). Native 2048: +4.0% over heat1 control; LL misses 295 → 193 lines/step. Handoff: HANDOFF.md + handoff/engine_misc1stack_vs_*.patch. Trainer landing = nethack-24h ablate_landing3.json (chain_p.sh; summarize with `summarize_ablate.py landing3`, tag not filename). Remaining CPU footprint is layout (grid lookups ~25/step), export, display, RNG: next CPU step is the structural movement-query redesign (MOVEMENT_ARCHITECTURE.md), a multi-week project; or move effort to GPU inference latency for collection-bound regimes. User's paired-seed learning A/B still required before landing anything.

## 2026-10-10 21:30: landing3 + direction
Trainer landing misc1_pgo vs incstack2_pgo: 5M/2048 +3.0%, 15M/2048 +2.6%, 15M/512 0.0% (GPU-bound). Day total ≈ +9.8% / +8.5% / +0.2%. USER DECISION: "I'd rather fix the root problem than fiddle with scheduling" → Phase 2 = structural: (1) unified per-cell record for the movement query + packed hot monster/object records; (2) direct incremental packed-obs export (skip the NLE-format intermediate). Invariant: packed obs hash b97835c62aaf388f over the corpus + full gate 0 diffs. First step: data-structure footprint (footprint_lines.py "by data structure" table) to size both legs.

## 2026-10-10 22:00: Phase 2 re-sized — footprint tool mis-ranks native costs
invview (inventory export as materialized view) flat natively (−0.2% @2048) despite 13 KB/step of object reads in the emulated footprint; 5th footprint-named flat candidate (mload, mbits, kbits, invview, + misc1 tiny). Native truth comes from the causal warming method (movement_causal_tsc_20261009): all data-structure groups together = 16% of the 2048 step; data layout ≤ ~12% more. The +67% burst ceiling lives mostly outside layout: pages/TLB (70-87 distinct 4 KiB pages/step/game; ctx alone 171 KB = 42 pages; one-hugepage-per-game tried once: small gain, 4x RSS; multi-game 2 MiB slab prepared, never tested), instruction/branch state, obs write path. Running: TLB census via owned page-touch one step ahead (heat1pf mode 256, pf_screen.sh tlb2048/tlb512). If positive → huge-page slabs (bit-exact by construction) are the structural fix to build first. Do NOT run more cache/view candidates off the emulated footprint.

## 2026-10-10 22:30: Phase 2 attribution CLOSED, decision with user
Cold-start 40% of step @2048: data structures 16 pts (≤12 left for a layout rewrite), TLB 0 (page-touch −0.5%/−1.4%; prefetch+pages −2.4%), remainder ~24 pts = instruction/branch/L1-L2 state → only temporal locality (scheduling) reaches it. Owned software prefetch CLOSED in every form. User chose "fix the root problem, no scheduling" before seeing this; the picture + three options were handed over (bank stack via paired-seed A/B; data-layout rewrite ≤12%; regime-gated recheck scheduler; GPU inference latency for 15M/512). Awaiting the user's pick. All numbers in PROGRAM.md "PHASE 2 STATUS" and HANDOFF.md "Phase 2 findings".

## 2026-10-10 22:45 CORRECTION: the fundamental rewrite is a COMPUTE lever, not layout
User pushed back ("hard to believe a rewrite can't recover anything") — right: the cold-start attribution bounds only layout work. Instruction census (exact callgrind Ir, PROGRAM.md 22:45): 555K instructions per policy step; monster turn (movemon→dochug→m_move→mfndpos_masked) ≈ 70% inclusive, m_move+mfndpos 180K self (32%); ~99 monster moves per decision ≈ 4K instr each. The Oct-8 MOVEMENT_ARCHITECTURE design (movement query as the unit: same ordered candidates/flags/RNG draws, far fewer instructions) is the rewrite worth doing: plausibly 20-30% of the step, regime-independent, sized by exact counts. Size compute work by Ir, locality work by native warming; never by the emulated footprint.

## 2026-10-10 23:10: PHASE 3 OPENED — monster-turn subsystem redesign (user: "ok do it")
Compute lever, not cache: 555K instr/step, monster turn 73%. Step mt1 = terrain LUT in mfndpos_masked (make_mt1.py on misc1, chain_s.sh); verify twin = -DNH_MOVEMENT_MASK_VERIFY (mfndpos_reference per call; panics→MFNDPOS_MISMATCH lines). Metric = callgrind Ir census (python one-liner over callgrind.lines_<label>.out.1), ABBA native, full gate. Planned mt2-mt5 in PROGRAM.md PHASE 3. Scope/contract fixed: signatures and consumers unchanged, same RNG draws.

## 2026-10-10 ~23:45: PHASE 3 COMMITTED by user ("lets do the monster turn restructure ... as fast as possible")
Design doc: experiments/nethack-engine-scaling-20261010/PHASE3_DESIGN.md (what the subsystem does, instruction map, steps S1-S6 with budgets, −12..20% of the step). mt1 (terrain LUT) flat natively (−0.2/−0.5%), full gate 0 diffs: predicates were single compares; no hotspot anywhere in the subsystem (largest line 7K = canspotmon, 1.3%). Lever = compute each fact once per (monster, turn)/(monster, species) + mask-fold cells + inline helpers (15K call overhead); RNG draw order untouched. Twins: fact recomputed at point of use + mfndpos_reference. Next: S1 species word (keyed on species index, 8 spare bytes in struct monst) + S2 per-move fact record.

## 2026-10-11 ~01:00: Phase 3 ladder status
KEPT: mt2 species word (−14K instr, +0.8%/+0.6%), mt3 always_inline helpers (−17.5K, +1.0%/+1.2%); cumulative 554.7K → 523.1K (−5.7%), 2048 native 243.8K → 248.6K. DROPPED: mt1 terrain LUT (+3K instr), mt4 mask-structured mfndpos (−2.1%/−1.7%: 9 neighbourhood masks per call cost what 8 cells of bit tests save; 56 B column records = 3 lines). Lessons: (1) tables/masks don't beat single compares; (2) inlining + cross-call optimization was the best lever; (3) 8-cell neighbourhoods are too small to amortize per-call mask assembly. Queued (chain_step.sh, serial, each waits for the previous CHAIN_*_DONE): mt5 (MDISP implies monster; track mask), mt6 (hero perception snapshot, twin -DNLE_HP_VERIFY), mt7 (16-lane byte fobj scan). Then: final census, PGO fold (build_pgo.py), trainer landing (make_landing3.py pattern), handoff. Tools: ir_compare.py <labelA> <labelB>; chain_step.sh <name> <base> <marker_log> <marker>. RULE: nothing but log appends while a native screen runs (even copytree+gen_ctx cost a run 8%).

## 2026-10-11 02:20 SESSION END (usage limit) — READ FIRST next session
Phase 3 ledger: kept mt2, mt3, mt5 (misc1 → mt2 → mt3 → mt5 stack, all full-gated); dropped mt1, mt4, mt6. Instructions 554.7K → 525.8K (−5.2%); native 2048 +2.4% vs misc1. mt7 (byte fobj scan) screening at cut-off. chain_finish.sh (running unattended) waits for mt7, picks FINAL (mt7 or mt5), runs chain_fold.sh FINAL landing4: PGO build engines/FINAL_pgo, trainer landing ablate_landing4 (vs misc1_pgo), census. Check: PROGRAM.md tail ("FINAL="), scratchpad/chain_finish.log, `cd nethack-24h-20261009 && python3 summarize_ablate.py landing4`. Then: update HANDOFF.md (Phase 3 section + patches: diff engines/FINAL/source vs incstack2/source and vs fork HEAD), user's paired-seed learning A/B before landing. Honest conclusion: bit-exact instruction reduction of the monster turn is near its floor (~−6..−8%); remaining levers are RNG/rule changes (user decision) or the scheduling/temporal-locality route the user set aside.

## 2026-10-11 03:00 PHASE 3 COMPLETE — FINAL = mt7
Stack misc1 → mt2 → mt3 → mt5 → mt7, all full-gated. Instructions 554.7K → 520.2K (−6.2%). landing4 (mt7_pgo vs misc1_pgo): +1.6% / +1.7% / 0.0%; day total ≈ +11.6% / +10.3% / +0.2%. Handoff: HANDOFF.md (03:00 section) + handoff/engine_mt7stack_vs_*.patch + libnethack_mt7_pgo.so. Bit-exact monster-turn reduction is at its floor (remaining levers ≤5K each); next steps are decisions: RNG change, rule changes, or temporal-locality scheduling. User's paired-seed learning A/B still required before landing.

## 2026-10-11 03:45: -march=native on the engine is NEGATIVE (−0.3% @512, −1.0% @2048, gates identical). Keep generic x86-64 + LTO + PGO. Engine is branchy integer code; no ISA lever.

## 2026-10-11 ~05:00 PHASE 4 (cohort architecture) opened; curve measured
Step time vs games at 32 workers (mt7): 16/worker 99.6 µs, 32: 113, 48: 125, 64: 128, 96-128: 128.5 (PLATEAU). Knee = L2 (~1 MB per hyperthread), L3 not binding. Scheduling prize at current footprint = 1.29x (not burst's 1.67x). Cohort = 16 games/worker. Prototype harness_cohort/replay_cohort.c (COHORT_A/K/LAT_US/PIN), matrix cohort_screen.sh → screens/cohort. Design PHASE4_COHORT.md. Next engine idea mt8 = per-TURN movement-class planes (amortized masks; mt4 failed only because per-call), budget −10%.

## 2026-10-11 05:30 PHASE 4 Stage 1 RESULT (big): cohort scheduler, bit-exact, 2048 games
Baseline 248K. Burst bound (1 cohort of 16, no latency) +70% per core (421K busy, 327K wall with static P/E imbalance). Ping-pong (2 cohorts alternating) with 300/600/1000 µs emulated inference latency: +43/+40/+38% per core, no idle, +18/+15/+7.5% wall unbalanced. Pinning irrelevant. Static ownership alone +11% per core. Design for the trainer = time-windowed dynamic batching (forwards of 128-256 agents every 100-200 µs; cohort latency 300-600 µs) replacing the 4-buffer barrier; no global barrier fixes P/E imbalance. Files: harness_cohort/replay_cohort.c, cohort_screen.sh, screens/cohort/*.log, PHASE4_COHORT.md, PROGRAM.md Stage 0/1 tables. Next: Stage 2 GPU small-batch forward latency (run_scale.py --agents), then the trainer patch (hand off; pufferl/trainer infra off-limits to edit in place).

## 2026-10-11 06:10: trainer already has cohort knobs
src/pufferl.cu (trainer infra: patch only): PUF_COHORT_BUFFERS (buffers per resident group), PUF_COHORT_STEPS (horizon steps per group turn; horizon % steps == 0), --vec.num_buffers via run_scale --buffers 4/8/16; apb must be a multiple of 128. b16c4 = 16 buffers x 128 agents in groups of 4 = 16 games/worker resident = the L2-fit cohort. Campaign ablate_cohort.json (14 arms, widths 512/1024, incpack_v39 + mt7_pgo) running; results → summarize_ablate.py cohort (tag), PROGRAM.md. Trainer at 512 agents ≈ 296K SPS vs 242K at 2048 (reported sps scales by 2048/agents because epochs are fixed 262144 agent-steps).

## 2026-10-11 06:30 PHASE 4 RESULT — cohort knobs in the trainer: +26% @5M/2048, +12% @15M/2048 (no code change)
--vec.num_buffers=16 PUF_COHORT_BUFFERS=4 PUF_COHORT_STEPS=64 (16 games/worker resident). b8c2 loses at 15M; 1024-agent groups half the gain. Day total 5M/2048 ≈ 219K → 303K (+38%). Recorded in HANDOFF.md (06:30 section), PROGRAM.md Stage 3 table. Next: 15M/512 check (queued), mt8 (per-turn class planes) running, then P/E-aware ownership + dynamic-batching patch + footprint.

## 2026-10-11 08:10: mt8 (per-turn movement-class planes) DROPPED — ABBA vs mt7 −2.1% @512, −2.8% @2048 (clean screen), verify exact. With mt4: no mask formulation beats the cell loop for a 3x3 neighbourhood; the planes add working set. Phase 3 FINAL stays mt7. Full gate skipped (dropped layer), census kept (ir_compare lines_mt7 lines_mt8 in PROGRAM.md).
## 2026-10-11 09:00: regime anatomy from BATCH_PERF (cohort runs): 5M/2048 rollout 0.862 s vs PPO 0.544 s concurrent (0.483 alone) → still collection-bound by 0.32 s, ceiling ≈ 480K SPS if rollout matched PPO. 15M/2048 rollout 0.995 ≈ PPO 0.984 (0.842 alone; inference contention costs PPO 17%) → balanced, ≤ +18% left and only via smaller GPU footprint of inference + rollout together. Pool-timing anatomy queued (ablate_pooltiming.json, chain_pooltiming.sh, pool_timing_report.py in nethack-24h-20261009) to split the 0.86 s into busy/tail/idle.
## 2026-10-11 09:30 Stage 4 anatomy DECISION: pool near saturation at 5M (cohort gain = L2 per-step cost 135→100 µs exactly); forward latency is launch/contention-bound (0.36 ms @512 vs 0.29-0.39 @128 agents, width 512; 0.95 vs 0.79 @1024 under PPO) so dynamic batching is NOT a lever and 15M/2048 is balanced (≤ +19%, GPU-side only). No scheduler/dynamic-batching patch. Deliverables: trainer_cohort_ini_keys.patch (vec.cohort_buffers / vec.cohort_steps ini keys, built as 24h binaries/cohort_ini, validation ablate_ini.json) + per-step engine cost program (IPC ≈ 0.9 → branch census first). Landmines: thread sampler must match the trainer argv[0] anchored (launcher python also contains the binary path); sample inside the run window (run ends at ~60 s); trainer build needs the reference flags "-DPUF_MUON_OUTPLACE -lcuda" (attribution_v37-build.json).
## 2026-10-11 09:45 PHASE 4 CLOSED: trainer_cohort_ini_keys.patch VALIDATED (ctrl 239,009 / env 298,293 / ini-keys 296,658; BATCH_PROOF identical all arms; needs the env-pool handoff first). HANDOFF.md "Phase 4 close-out" has the full picture; per-step cost = instructions 520K (monster turn 60%) + 5.4K mispredicts + I1 1,910/D1 1,290 misses. Harness: run_scale.py --extra/--source; patched trainer must run from the patched source tree (default.ini is read from cwd).
## 2026-10-11 10:00 CORRECTION to the 09:30 decision: measured per-thread CPU shows the cohort config leaves the pool 23% idle (workers 0.77 vs 0.90 in control) → ~+17% scheduling slack exists. Convoy hypothesis (4 buffers of a group fall into lockstep, pool starves during their shared GPU phase). Testing PUF_COHORT_ACTIVE (semaphore: max buffers of a group in env phase) in trainer_cohort/source, binary cohort_act, chain_active.sh / ablate_active.json (act_ctrl/act1/act2/act3). Proof gate = BATCH_PROOF identical.
## 2026-10-11 10:10: convoy (PUF_COHORT_ACTIVE) and wake-latency (PUF_POOL_SPIN_US) hypotheses both REFUTED (−5..−22%); the "23% idle" was hyperthread idle (fake capacity). NEW FINDING: fewer pool workers wins under the cohort config: 32 → 24 workers +7.0% (319,929), 28 +3.6%; ladder 16-36 + 15M check running (ablate_workers*.json). PUF_POOL_WORKERS is an existing env knob (repo: derived from vec.num_threads).
## 2026-10-11 10:20 worker ladder DONE (5M/2048 cohort config): 16 278.6K | 20 309.2K | 22 315.2K | 24 319.9K | 26 321.9K | 28 309.7K | 32 299.1K | 36 294.8K → one pool worker per physical core (24-26) is +7% over 32; proofs identical. 15M/2048 check running (chain_workers15m.sh). Recommend PUF_POOL_WORKERS=24..26 with the cohort config; repo maps pool size from vec.num_threads (experiment trainer: workers = num_threads/buffers*buffers − 12 unless PUF_POOL_WORKERS).
## 2026-10-11 10:40 PHASE 4 FINAL: 5M/2048 240K → 320K (+34%: cohort knobs +26%, pool workers 32→24-26 +7%); 15M/2048 233K → 263K (+13%, workers neutral); 15M/512 unchanged. Patches: handoff/trainer_cohort_ini_keys.patch (land this; needs env-pool handoff) + trainer_cohort_knobs.patch (record). All proofs identical. Next lever = per-game-step CPU cost in the monster turn (engine), not scheduling. Landmines: never dict() repeated flags; kill campaign → wait GPU idle → kill trainer.
## 2026-10-11 11:05 BATCH SCALING: 4096 agents cohort (32x128 g4 s64, 24 w) 5M 344,115 (+36% vs 4x1024 control 253,862; +7.5% over 2048 cohort 320K) — env side batch-invariant now; 15M 262,961 = 2048's 263K (PPO-bound). runner --buffers choices widened to 32/64; sps_from_log.py reads SPS for any agent count (runner's own sps is wrong off 2048).
## 2026-10-11 11:25 SHAPES: 8192x128 OOMs (15.5 GB @4096); mb 32K: 5M flat (299K), 15M/2048 259K vs 263K → 15M is ROLLOUT-bound (forward latency 0.79 ms/128 agents @1024 sets a 1.96 ms group-step period), NOT PPO-bound — correction to the morning reading; next GPU target = actor forward kernel count. User stopped the horizon-64 8192 probe; don't launch shape probes unasked.
## 2026-10-11 11:40 USER TARGET: env side only, 500K SPS this box / 1M bigger box (sweeps: more rollouts, faster). Pool ceiling 343K at 70 µs/step (5M/4096 = 344K already there). Ladder: host-thread knobs → heterogeneous P/E ownership (per-worker stats first) → pipeline depth 8 @15M → display/vision/obs pass → exact-16 groups ≈ 440-460K; last 10% = monster turn (RNG-order freedom, declined). Keep pushing env side; don't propose GPU work unless asked.
## 2026-10-11 12:35 POOL ANATOMY FINAL (5M/4096, 24 pinned): workers 90.6% stepping, 8.9% idle (GPU round trip), 0.4% scan, 0.1% off-CPU; steady-state 59 µs (P) / 71 µs (E) per game step → capacity 361K, achieved 351K. Scheduling CLOSED (+9%: 24 workers + PUF_CPU_AFFINITY=1; depth-8 −5%, pin32 301K, convoy/spin/knobs null). Ceiling at current per-step cost ≈ 385K; 500K needs −30% per step = engine (display/vision/obs ~5%; monster turn needs RNG-order freedom — decision for the user).
## 2026-10-11 ~14:00 ITEM 1 (display/vision/obs bit-exact pass, user "Do 1 for now"): dv1 (per-call fast path at the 2 newsym of a monster move) = null: its checks cost 103 instr/call = newsym's unseen path itself (+0.12% instr, clock flat), full gate 0, dropped. dv2 running (chain_step2.sh dv2 mt7; make_dv2.py): hero-global sensing flags hoisted into nh_display_quiet (recalc at movemon, cleared by make_blinded), ~25 instr/call → expect −13K/step; it is the real test of whether cheap instructions move the clock. Facts: 86 monster moves/step, 12.6 movemon rounds/step (multi-turn occupations), 221 newsym/step (172 from moves). Verify define NLE_DISPLAY_VERIFY (chain_step2.sh adds it).
## 2026-10-11 ~15:30 dv4 KEPT (make_dv4.py from mt7): sense bitmask (nh_display_sense, VALID bit; recalc at movemon, cleared by make_blinded/Blindf_on/Blindf_off/set_uasmon) + nh_newsym_moved at the 2 move-time newsym sites; verify 0 mismatches, 97.7% skipped, full gate 0, −8.3K instr (−1.6%), ABBA +1.3% @512 / +0.35% @2048. RULE UPDATE: trainer runs the L2-resident (512-like) regime now → 512 is the representative harness number. dv1/dv2/dv3 dropped (dv1: checks cost = newsym; dv2: 154 twin mismatches (sensing can turn on mid-movemon via blindfold/form change); dv3: flag dark for infravision/warning heroes). Engine stack: mt7 → dv4.
## 2026-10-11 ~16:30 ITEM 1 CLOSED with dv4 only. dv5 (lazy screen flush) DROPPED: corpus obs hash identical but goldens diverge — chars/colors/specials are mapglyph() print-time values (object pile, hero square), NLE reference = eager-flush staleness; LESSON: the golden gate (glyphs+chars+colors+specials+blstats+message) is the bit-exact contract, the packed-obs corpus hash is weaker. Folding dv4: build_pgo.py dv4 → dv4_pgo; chain_land5.sh = quick gates + trainer ABBA vs mt7_pgo in the cohort regime (ablate_landing5.json: 5M/4096 + 15M/2048, 24 workers pinned, SPS via sps_from_log.py).
## 2026-10-11 ~17:00 dv4 trainer landing (PGO vs PGO, cohort regime): 5M/4096 +0.28% (349.9K → 350.9K) — harness +1.3% shrinks to noise-band in production; handoff/engine_dv4stack_vs_mt7.patch (10 files) + _vs_fork_HEAD.patch (119) + libnethack_dv4_pgo.so (sha aae28964d8c3bf77) exported; 15M/2048 landing pending. Item 1 total ≈ +0.3% in the trainer: display/vision/obs is NOT where 500K comes from.
## 2026-10-11 17:15 ITEM 1 VERDICT: dv4 neutral in the trainer (5M/4096 +0.3%, 15M/2048 −0.2%; harness +1.3% @512 did not survive PGO+saturated pool). Recommended engine stack stays mt7; dv4 optional (patches + PGO lib in handoff/). Display/vision/obs = ~0 in production. HANDOFF.md "Item 1 close-out". Next lever only: monster turn with RNG-order freedom (user decision) or batched engine.

## 2026-10-11 evening (program dir /puffertank/experiments/nethack-rng-freedom-20261011, all on backup branch under optimization-backup/20261011/rng-freedom)
- RNG-stream freedom opened by the user: rm1 (multiply-high RND) +0.8% = null; rc1/rc2 census: 520 draws/step, 6.9 turns/step, 105 monster moves/step,
  appr 66/23/11%, 2.7 legal cells; lz0 bit-exact refactor passed all gates; lz1 lazy selection designed (+6-9% est.) PARKED pending user call on bit-exactness.
- Macro removal (RUN/SEARCH20): 81% of game turns are counted-search occupations; young-policy live ABBA −3.4%; mature-model estimate env ×2.8 per step
  but PPO caps 5M at ~485K and 15M gains 0; 4x less game time per hour. Parked. LANDMINE: fast-protocol replay ignores action masks — use PUF_LIVE_AFTER_WARM=1.
- Cohort on other envs (breakout, drone, craftax, native shapes): always slower (forward count ∝ 1/buffer); cohort = NetHack-class only, default off.
- Forward anatomy 15M: 128-row forward 195 µs alone (57 kernels, launch-floor bound), 744 µs contended; PPO alone 0.83 s vs 0.98 contended at 15M/2048.
  Probes: kernel COUNT is not the cost (+50 kernels −2.6%); inference SM-time is (24% of GPU/epoch, PPO loses ~2/3 of that). Fusion bounded ≤ +5-10%
  (not built); narrowing null (numerics-exact patch kept); Triton rec kernel at 128 rows slower than cuBLAS; table cache 0%; L2 persistence 0%.
- Attribution ladders (stock → full): engine +57..127% everywhere (59-75% of gain); GPU kernels+lanes +24% at 15M, 0 env-bound; cohort +41-43% at 5M/2048-4096,
  +17% at 15M/2048 (interacts with GPU items); grad overlap −2..−6% collection-bound, +1% GPU-bound; prio/waits +5-13% collection-bound, 0 at 15M/512.
- Scaling: 15M flat vs agents (260-265K), mb 4096→8192 +11-16% then flat; 15M 4096×128 mb16384 = 281K best. 5M rollout-bound: mb irrelevant, agents at
  constant batch 323→354→405K (2048→4096→8192); 5M 4096×128 mb8192 = 406K. Depth-1 (one active 512 buffer) −40..−46%; depth-2 1024 resident −10%.
  Identity games_in_flight = rows_per_forward × groups tested at every corner; recipe (16×128 g4 s64, 24 pinned) is the optimum on this box.
- V-trace: vtrace=1 double-counts the IS correction (handoff patch + kernel check in experiments/vtrace-actor-fix-20261011); user raising with maintainer.
- 2026-10-11 22:00 lz1/lz2 lazy neighbour selection BUILT and measured: twin exact (0 mismatches), crash gates clean, but +4% SLOWER per game
  step under the mature champion playing live (80 → 83 us); 42% fallbacks (tracked-cell rule needs cnt). RNG-freedom program CLOSED. Replay-mode
  ABBA of a diverging engine is regime drift (young games) — use frozen mature policy + PUF_LIVE_AFTER_WARM=1 + POOL_WORKER us_per_step.
  Engine remainder is bit-exact and small (movers list −3%, dochugw canspotmon −1%, memoisation −2..3%). Attribution/scaling tables in the ledger.
- 2026-10-11 22:27 OVERNIGHT: 10 seeds × 1B champion config running sequentially → /puffertank/docker/champion10_20261011 (host disk; RESULTS.txt,
  s3001..s3010/). Experiment stack (cohort_d8 + mt7_pgo), no pinning (eval pool asserts with PUF_CPU_AFFINITY). Direct trainer runs need
  NETHACKDIR and PUF_PERF_LOADED_PROOF. Backup-branch pushes blocked (VS Code credential path down): commits cd307fe8+ are local in the worktree.

## 2026-10-12 LANDMINE: the mt7 ladder segfaulted every live 1B run (fixed)
All 10 overnight champion seeds (cohort_d8 + mt7_pgo) died rc=139 at 190-719M steps; deterministic per seed (s3002 at epoch 725 twice).
ROOT CAUSE: ladder accessor `nh_tile_at(dlevel_t*, unsigned int x, unsigned int y)` (rm.h) behind NH_TILE, which replaced all 760
levl[][] sites. Vanilla's `levl[x][y-1]` at y=0 aliases in-bounds with signed ints; unsigned zero-extends to 0xffffffff -> 24 GB OOB
(is_drawbridge_wall via look_here/pickup/spoteffects, hero on a door at row 0). Fix = `int x, int y` (one line, bit-exact by construction):
engines/tile_signed + tile_signed_pgo, quick gates 10/10 PASS, corpus hash b79eb25d93ca6d29 unchanged; backup fast-nle commit e4d8e6e8f.
LESSON: every ladder gate is corpus REPLAY; no live run on the experiment stack had exceeded ~300 epochs before. Any engine change
must get one full live 1B seed (under gdb: free, deterministic repro) before it counts as landable. Campaign rerun: run10_fixed.sh.
2026-10-12 09:29 fixed/s3001 = first clean 1B live run on cohort_d8 + tile_signed_pgo: 81 min, 209K SPS, inline 10K eval 9714.6 (in band).
Campaign run10_fixed.sh continues (s3002..s3010, ~80 min each under gdb) -> fixed/RESULTS_FIXED.txt; result inis at fixed/s<seed>/logs/nethack/.

## 2026-10-12 scheduling line REOPENED on the user's "find this"
The 10-11 ledger closed scheduling (+9% banked: 24 pinned workers; cohorts/convoy/spin/depth-8/weighted ownership null or negative), but the
cohort matrix still shows A2 ping-pong +38..43% per core vs today's A4 +11%, lost to static ownership's P/E imbalance. New harness in
/puffertank/experiments/nethack-scheduler-20261012: sticky-ownership cohorts with borrow/migrate stealing + dynamic-batching latency model
(replay_sched.c) vs a latency-matched trainer-pool emulation (replay_pool.c). Decision rule: ≥ +10% wall at 2048 with wall/busy ≥ 0.95 under
5M-like (W200/F350) or 15M-like (W400/F800) latency → trainer design handoff. Screen queued behind the champion campaign (screens/summary.txt).
Caveat to repeat to the user: 15M/512 on this box is GPU-bound, so a CPU scheduler win shows at 5M / 2048+ games / a GPU-rich box.

## 2026-10-12 14:25 SCHEDULER WIN SHOWN (CPU harness, bit-exact): borrow-when-idle hybrid
Pass 3+4 (REPLICATED, spread 1.7%) of experiments/nethack-scheduler-20261012: per-core ownership of 2-game cohorts + lazy growth + borrow one tick of another core's ready
cohort only when own wait > 30 us + tail steal/split = 2048 games: +11..14% wall over today's pool at 350 us round trip, +14..15% at 800 us, +13% at 150 us (lean forward),
wall/busy 0.95-0.97, only 5-7% of ticks borrowed, hashes identical. 512 games mixed (ceiling +8%). Eager borrowing (threshold 0) erodes
residency (20-42% borrowed, +0.5..8%). Cohorts of 8 lose the gain. Harness: replay_sched{,2,3,4}.c + replay_pool.c (trainer pool emulation),
analyze.py; ledger PROGRAM.md there. Trainer realisation = per-game ownership + borrow-when-idle + per-window batched inference (forward <= window
or 2 streams) — trainer infra, patch only. Translates to training SPS only in collection-bound regimes (5M / 2048+ / bigger box), not 15M/512 here.

## 2026-10-12 16:05 SCHEDULER HARNESS CLOSED — REPORT.md in experiments/nethack-scheduler-20261012 (backup commit in optimization-backup/20261012/scheduler)
Final design (knob-free): per-game ownership, lazy active-set growth, borrow-when-idle via event-driven ready buckets (spin, never sleep), tail steal/split,
segment = batch horizon, inference window = forward time. 2048 games: +11.0% at 350 us, +6.1% at 800 us, +10-13% at 150 us over today's pool (hashes
identical, reproduced, spread 1.8%). 512 games: −2..−9% at 350 us (Little's law: 21 games/core cannot cover the round trip; NOT an implementation flaw —
event-driven version identical), +13..20% at 800 us. SELECTION RULE: hybrid at ≥ ~40 games per worker, pool below. Fallen knobs: fixed in-flight count,
weights/migration, group refill, borrow threshold, cohort size>1, segment length (2048), big-forward windows (−7.5% rollout > +5% PPO). Next = trainer build in
the experiment copy (ownership table + ready queue + windowed padded gather), gate BATCH_PROOF, A/B 5M/2048 & 5M/4096; expected ~+10% training SPS there, 0 at 15M/512.

## 2026-10-12 17:50 TRAINER SCHEDULER BUILT AND MEASURED (experiments/nethack-scheduler-20261012/trainer; backup commit dc02e9c2)
PUF_SCHED=1 path in the experiment trainer copy (env_sched.h + pufferl patch): bit-exact (BATCH_PROOF + STATE_PROOF identical to the pool after 44 epochs).
Fast-protocol SPS: 5M/2048 +3.8% (reproduced), 5M/4096 +2.7%, 15M/2048 −9.5% (inference-bound; pool stays). The harness's +11% did not transfer: ratchet
(fixed: adaptive cap), slot-thread memcpy on P siblings (fixed: zero-copy PCIe gather), borrowed cold ticks 15-18% (residual), harness emulation optimism.
Knobs that matter in the trainer: PUF_SCHED_HOT_CAP=16 (or adaptive k=1.5), PUF_SCHED_PWEIGHT=1.25, 4 slots, zero-copy on. Build via trainer/build.py <label>
(flags fixed: -lcublasLt -lcuda), A/B via nethack-24h-20261009/campaign_ablate.py with trainer/ab_*.json. Honest state: a +3-4% env-side win at 5M on this
box, not the 10%+ hoped; next levers are borrow-cold cost (same-L2-cluster borrowing under test) and per-forward overhead (gather kernel ~85 us).

## 2026-10-13 ROTATION COST = BRANCH PREDICTION (hardware counters; host perf attach — in-container perf blocked by Docker seccomp, host sysctl set to 1)
Per 1000 instr, rotation 1 → 16: CPI 350 → 434, branch misses 2.97 → 5.30 (+78%, ≈ 55% of the extra cycles), L1d misses 2.44 → 2.90 (+19%), L1i +9%,
TLB flat. Simulators (callgrind) under-reported branches 10x. Procedure: scratchpad perf_rot/host_perf.sh (host, sudo) + container rotation runs;
overnight queue 13→14 Oct in experiments/nethack-scheduler-20261012/overnight (scheduler map, perf matrix incl. topdown + perf record, PGO vs plain,
trainer perf pool vs sched, live LEARNING proof pair, PR693 ws32). Also 13 Oct: batched-DMA gather (cudaMemcpyBatchAsync) → scheduler +7-8% at 5M/2048
(cap12), forward 700 → 490 us; LIVE_PROOF identical vs pool.

## 2026-10-14 ENGINE MAP WITH HARDWARE COUNTERS (experiments/nethack-scheduler-20261012/overnight/function_map.txt; REPORT.md there)
Rotation cost = conditional-branch mispredicts (~60%) + L1d (~15%): per Kinstr rot1→16 mispredicts 2.99→5.30, cycles 350→434; TLB nil; PGO halves I-cache
misses (net +13%/step). Function map (cycles%/mispredict%): m_move 23.5/28.9, mfndpos 13.8/12.8, nethack_pack_obs 7.4/9.1, movemon 5.2/4.1, nh_fobj_next
4.5/4.5, newsym 4.0/2.9, dochug 3.7/2.8, isaac64 3.4, fill_obs 2.4/3.7, moveloop 2.3 (8.6% of I-cache misses). Rotation-sensitive: m_move, pack_obs,
mfndpos, fill_obs, nh_fobj_next. Scheduler by population (trainer, batched gather): +6-7% at 2048 only; 0 at 4096; −5% at 8192; −2% at 15M → selection
rule = scheduler at 2048 on this box. Live LEARNING proof identical over 150 epochs. Perf method: host daemon perf_rot/host_perf_server.sh + anchored
full-path pgrep patterns (loose patterns matched host-side watch processes → pid 1 / stale pid: two wasted passes); in-container perf blocked by seccomp.
2026-10-14 05:10 trainer-level perf: scheduler slot threads = 17.4% of process cycles (spinning on P siblings), workers' spin 3.9%; engine mispredict
distribution unchanged pool vs sched. Next scheduler item: sleeping slot wait / slot pin → measure P0-3 vs P4-7 step cost. Perf pipeline landmines: launcher
shells carrying the pgrep pattern in argv, pgrep without regex alternation, sed in-place truncation of spec files, campaign runner skipping labels with
stale .results.json — all documented in PROGRAM.md (nethack-scheduler-20261012).

## 2026-10-14 line-level engine map + first bit-exact rewrites (experiments/nethack-engine-lines-20261014)
- Method that works on this box: host perf record (perf_rot server) on the pinned rotation-16 harness, then in the container `perf script -F event,ip,sym,symoff,dso` + addr2line -i against a **-g twin** of the PGO engine (same source, profiles COPIED with the build-path segment renamed in the .gcda names, -Wno-error=coverage-mismatch; machine code identical modulo local label names) — perf annotate --symfs fails (build-id mismatch) and this perf has no --event flag. Scripts: perf_rot/annot_script.py, engines/tile_signed_pgo_g.
- Findings: m_move's <=9-candidate selection loop (monmove.c ~1307-1336 + nh_move_position_bit + should_displace) = 43% of m_move mispredicts = 12.6% of ALL mispredicts, 6.6% of cycles; mfndpos pool/lava per-cell test = 32% of its mispredicts; nethack_pack_obs cost is the ACTION MASK (compute_mask/slot_usable/zt_blocked = 65% of the function, 4.8% of cycles), not the grid scan (10%).
- RESULTS (all bit-exact: 5 quick gates, 16,777,216-decision corpus 0 diff, trainer BATCH_PROOF 8 arms identical, LIVE learning 150 epochs identical): selA +3.95% per step native (m_move mispredicts −37%, total −14%/step), selD = A + itsstuck reorder +4.05%, selE = D + track-match mask + squeeze mask +4.77% (KEEPER, landed), selB (mfndpos pool/lava/diagonal column masks) = NULL increment (mispredict samples were skid; mask prep costs what the removed tests save) → parked; C (mask header: per-verb zt slot bitmask, no per-slot WIELD rescan) +1.3%; trainer 5M/2048 us_per_step −2.5..−3.5% (SPS noise ±3% hides it). Landed as commits in BOTH backup worktrees (fast-nle: A+D; pufferlib: C) + handoff/ patches + README; user pushes. Native harness (replay_sched6 rot16 cpu 2) repeats to 0.01% → use it for any engine A/B, not trainer SPS.
- Lesson: perf line attribution has ~1-2 instruction skid; a branch that "shows" mispredicts may be the victim of the previous branch — verify with a candidate record before building on it (B).
- Candidates: selA (branch-free select/position bit/min), selB (= A + pool/lava/door/drawbridge column masks + diagonal prefilter in mfndpos; masks set in nh_move_typ_set), C (mask: per-verb zt slot bitmask + no per-slot WIELD rescan; env header, applies to trainer + harness). Both engines pass the 5 quick gates; results in PROGRAM.md there.
- Slot-thread wait CLOSED (spin = tpause > condvar; sibling penalty is gather work).

## 2026-10-14 LATENCY PROGRAM (experiments/nethack-latency-20261014) — the breakthrough path to 500K on this box
- Rotation tax is set by the inference round trip: cap ≈ 1.25·rt/step + 1 (12 at rt 390). Ladder: P-core rot1→16 −19.6%, E-core −14.3%.
- The GPU is KERNEL-COUNT bound at 2048: ~3,300 forwards/s × 67 kernels; more slots make forwards slower (8 slots 683 us, 16 slots 1409 us). cuBLASLt
  picks split-K (35 Kernel2 + 12 reduce launches ≈ 285 us of the 383 us forward).
- Mock forward (K tiny kernels, recorded actions): K=4 → 419K at 2048 (+10%), 455K at 4096 (+12% over pool), 474K at 8192; K=1 too tight (cap 2.2).
- Stage A (sched_v15, exact: LIVE digest 31e2e3deae720ef4 unchanged): fold 7 housekeeping → 2 kernels (PUF_SCHED_FOLD), 17 obs-only encoder kernels
  → 1 block-per-row nh_front_kernel (NH_FRONT_FUSED); graph 64 → 43 nodes, forward 484 → 383 us, SPS flat (remaining nodes carry the time).
- Stage B (sched_v16/v17): B0 per-epoch table refresh outside the graph + skip duplicate zero_term (exact); B1 fused minGRU layer (GEMM+gate,
  ping-pong buffers; numerics by tolerance); B2 custom small GEMM (16x64 tiles, fp32 acc, bias/ReLU) for all inference matmuls + decoder, padded-row
  cutoff (g_row_valid). Validation = live digest for exact stages, PUF_SCHED_DUMP logprob/value deltas for numeric stages, SPS/forward_us/cap.
- Code: trainer/source is the experiment copy; stage patches in experiments/nethack-latency-20261014/stage{A,B}/apply_*.py (handoff = diff vs cohort).
- 2026-10-14 CLOSE-OUT latency program: rotation tax CONFIRMED in situ (cap 6 → P −20%, E −22% per step, +25% SPS at zero idle) but gated by rt ≲ 200 us;
  nothing exact moved rt below ~290 (fold, front fusion, per-rollout tables, no-split-K, streaming gather, windows all exact & neutral; tensor-core GEMM
  correct but slower than cuBLASLt at M=128; borrow-delay knob shows idle 0.47-0.75 s/epoch at cap 6). GPU shared with PPO ~75% of the rollout inflates
  every inference kernel. PARKED; needs a resident inference kernel immune to training contention. Flags: NH_FRONT_FUSED, PUF_SCHED_FOLD, PUF_SCHED_TABLES,
  PUF_SCHED_SKIPDUP, PUF_SCHED_STREAM (exact), NH_GEMM_FUSED/NH_NO_SPLITK/PUF_SCHED_BORROW_US/PUF_SCHED_MOCK_FORWARD (experimental), all default off.
- 2026-10-14 13:13: live 1B seed 3001 under gdb on the landed engine (fastnle_ade PGO) exited normally (80 min, inline 10,039.6) → A+D+E cleared the mt7-landmine rule; pre-existing: seed 3002 SIGABRT at 12 min on tile_signed (champion10 fixed campaign), never chased.
- 2026-10-14 13:18 GPU-cap facts (5M, 4090): update 547 ms/epoch at mb 4096 → 430 flat from mb 8192; linear in replay_ratio (1.78 → 1.0: 310/249 ms); non-model floor ~195 ms/epoch per ratio-pass (per-sample update kernels). GPU-side SPS cap ≈ 610K @1.78, ~1.05M @1.0+mb32K. Larger mb slightly LOWERS net SPS here (−7% at 32K: training kernels stretch overlapped inference). Bigger box: ~18K SPS per server core env-side; 1M needs ~60 cores + ratio≈1 or an H100.
- 2026-10-14 13:27 update-floor anatomy (mb 32K): ~45% real GEMM FLOPs (~67 TFLOP/s eff.), ~32% custom encoder-backward kernels (nh_relu_bias_bwd 52 ms/epoch at 238 us per call = clear inefficiency), ~11% minGRU scans (per update, latency-bound over T=128). Levers: replay_ratio, relu_bias_bwd kernel, mb for the scan, then GPU size.
- 2026-10-14 17:30 round 2: C2 mask restructure LANDED (+3.9%/step native, +1.3% trainer, live digest exact; pufferlib backup c3b7dd5c); F micro-reorders null (+0.05%); -mtune gracemont/alderlake null; BOLT on PGO NEGATIVE (−3.5%, exact) — codegen levers exhausted; engine micro-ladder closed. Planning phase for monster-turn v2 opened: experiments/nethack-monster-turn-plan-20261014/PLAN.md (census first, kernel-equivalence validation standard, no code before plan review).
- 2026-10-15 00:51 MONSTER-TURN V2 ROUND CLOSED (plan dir experiments/nethack-monster-turn-plan-20261014, PLAN.md = ledger; backup commit on backup/nethack-optimizations-20261008 worktree): kernel v1.9 bit-exact (8-game hash, 34 goldens + fuzz, 128-game rotation hash, 16.7M-decision corpus 0 diffs, CG oracles 0 mismatches, trainer live digest 31e2e3deae720ef4); landing-style PGO vs landed fastnle_ade: P-core 31,211 → 37,912 (+21.5%), E-core 21,690 → 24,992 (+15.2%); trainer 5M/2048 +8.0%. Fast path covers 80.5% of monster moves. v1.8 slices (+2.4%): fixed-clock memo (nle_fill_fixed_tm re-seeded ISAAC every turn = 1.5% of Ir), eligibility word masks (probe-calibrated), lazy lined_up boulder decision, engraving column bitmap, list-walk prefetch, padded nh_track_near. v1.9 (t_at trap-bitmap gate etc.) null but exact. RNG LEAN ARM (NH_RNG_LEAN, inert): wyrand + Lemire + dead-draw skip = −1.2% in the trainer → Ir≠time, dropped. Packer P2+P4 (headers_p) +0.3%. NEXT EXACT LEVER: reuse view_from() when only lights changed (31% of executed recalcs, ≈1.1% of engine cycles) — designed in PLAN.md, not built. NOT LANDED on fast-nle (mt2_kernel.patch + the deferred live 1B seed under gdb). Replay harness cannot measure non-exact changes (trajectories diverge): use the trainer A/B.
- 2026-10-15 HEADROOM AUDIT opened (experiments/nethack-headroom-20261015/HEADROOM.md): host perf server works again (requests in
  /puffertank/docker/perf_rot/requests; container-side `perf report` WITHOUT --event, perf 7.0.0-29). v1.9 top-down: retiring 34% |
  frontend 34% | bad spec 22% | backend 10%; 43% uops via legacy decode; m_move_fast = 25 KB code, ~550 cycles + 9 mispredicts per call,
  32% of cycles. Engine is 91% of the harness step (packer 7.5%). Visible exact headroom ≈ 35-40% of step (map in HEADROOM.md).
