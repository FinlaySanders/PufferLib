# The 2x program: NetHack env, exact — subsystem by subsystem
(v1 drafted 2026-10-15 23:00; v2 23:40 restructured at the user's request: "doing subsystems one at a time", "work out how best to do this")

## 1. Target and scoreboard
Exactness is not negotiable: 8-game and 128-game hashes, five gate suites, a boundary oracle per subsystem, the 16.7M-decision corpus,
and one live 1B seed under gdb before landing.
| metric (mature corpus, PGO, 14900K) | landed | today (v2.3f) | 2x target |
|---|---:|---:|---:|
| whole box, env only, zero latency (2048 games, 24 workers, hybrid harness) | 608K | ~800K | 1.6M |
| whole box, trainer pool harness, 350 us round trip | (n/a) | ~506K | reported |
| one P-core, rotation 16, 128 games | 31.2K | 42.4K | 85K |
| one E-core, rotation 16 | (n/a) | 28.6K | 57K |
Box levers measured tonight: P-core hyperthreads +5.6% (not a 2x lever); hybrid scheduler not counted (trainer +2.7-3.8% at 5M,
-9.5% at 15M). So the 2x has to come from per-core work, subsystem by subsystem.

## 2. The subsystems (current engine, cycles / mispredicts by source file, outermost frame)
| # | subsystem | files | cycles | mispredicts | boundary (what goes in / comes out) |
|---|---|---|---:|---:|---|
| S1 | monster AI and movement | monmove.c 38%, mon.c 11%, muse/dogmove/mthrowu/mhitu ~3% | ~53% | ~54% | per monster turn: monster + neighbourhood + hero state and RNG in; position, track, flags, draws, display calls out |
| S2 | observation and interface | harness packer 13%, nle.c, winrl.cc, wintty/topl | ~15% | ~17% | per agent step: game state in; observation bytes out (already hashed every step) |
| S3 | vision and display | vision.c 5.7%, display.c 3.9%, mapglyph | ~10% | ~14% | per recalc: hero position, opacity, lights in; could-see/in-sight arrays, seenv, newsym calls out |
| S4 | turn loop and hero | allmain.c 4.1%, hack.c, detect.c, timeout.c, cmd.c, pickup/invent | ~9% | ~6% | per game turn |
| S5 | RNG | isaac64.c | 4.5% | 0% | draw stream (must be bit-identical) |
| S6 | libc in the step path | strings, memcpy, malloc | 4.4% | 4.8% | (callers in S2/S4) |
| — | build target | whole library | n/a | n/a | the library is built for baseline x86-64: no POPCNT/BMI/AVX2 (popcount is a libgcc call) |

### S1 in detail (the first subsystem) — measured 23:30 on v2.3f
Fast monster turn = dispatch (dochug_fast, ~95 cycles) + fast move (m_move_fast, ~430 cycles, ~4.3 mispredicts, ~19 uop-cache misses
per call), ~87-115 calls per agent step = ~34% of all cycles. (Instruction counts in this table are the move body only; the whole
turn is ~1,450 instructions at IPC ~2.9, see the code-level budget below.)
| fast-move phase | instr/call | cycles | mispredicts | uop-cache misses | notes from the code |
|---|---:|---:|---:|---:|---|
| entry, intent | 74 | 7% | 3% | 3% | set_apparxy called a second time (first in dispatch) |
| track following | 23 | 4% | 6% | 2% | |
| line of fire, load, likes | 43 | 9% | 9% | 8% | curr_mon_load walks the monster inventory on 93% of moves |
| object search | 122 | 20% | 18% | 28% | can_carry / onscary / touch_artifact per candidate object |
| legal-move window | 164 | 22% | 27% | 23% | 4 neighbour-mask extractions, door/diagonal/squeeze/worm rules, popcount as a libgcc call (18 instr) |
| selection | 147 | 25% | 28% | 18% | track hits recomputed per on-track bit (29 instr), popcount libgcc call (15 instr) |
| move execution | 33 | 3% | 0% | 2% | |
| post-move rules + display | 65 | 11% | 9% | 14% | two far-display checks, trap/door/bars/pickup/hide rules inline |
Dispatch per fast turn: hero guess + fear/range check before AND after the move (each draws rn2(5)), find_offensive after every move
(~51 instructions: line of fire + inventory walk, almost never true), attack tail.
Essential work per fast turn (what no exact implementation can skip): ~3.3 RNG draws, ~10 cache lines of monster/map/hero state, a
3x3 legality decision, a distance reduction, the position/track write, two display checks -> ~200 instructions. At IPC ~3 that is a
floor of ~70-100 cycles against ~530 today: the subsystem has ~5x headroom in principle; the plan targets ~150 cycles (3.5x).

### S1 code-level budget (00:10, from callgrind per line + inclusive callees and perf per line on v2.3f)
Correction: a fast monster turn is ~1,450 instructions and ~500 cycles (IPC ~2.9), not 670 instructions at IPC 1.55 (that divided the
move body alone by the whole turn). The turn is not stall-bound: it does ~3x the work it needs. The kernel is mostly instruction removal.
| piece of a fast monster turn (code) | instr today | kernel | how (exactness basis) |
|---|---:|---:|---|
| eligibility: mt2_status_ok loops ~6 masked status words, distance, flags | ~92 | ~25 | one AVX2 masked compare over the status bytes (same predicate) |
| dispatch before the move: wipe_engr, set_apparxy, distfleeck (rn2(5)), item/wield/spell blocks | ~100 | ~60 | draw kept; near-only blocks behind one distance test |
| entry: second set_apparxy, should_see, intent | ~74 | ~35 | second set_apparxy is a fixed point unless Invis/Displaced (hero word) |
| track following | ~23 | ~8 | |
| line of fire + carrying load (inventory walk + integer division) | ~60 | ~20 | per-monster load kept at minvent/owt writers, CG oracle recompute |
| object search when nothing can match (11-column gather) + callees | ~180 | ~15 | per-region OR of the per-cell category bytes -> skip the gather; full path only on a category match |
| legal-move window: 4 neighbourhood extractions (movement_masks.h ~96), plain test, door/diagonal/squeeze/worm | ~260 | ~60 | one combined special/pile/trap/gas column word kept by the bitmap writers; door rules only with a door bit |
| selection: popcount libcalls 33, track mask + hit recompute 43, shortsighted 14, reduction 35 | ~150 | ~45 | POPCNT (step 0), per-bit track j-masks, fixed 4-entry track loop |
| move execution | ~33 | ~30 | |
| post-move: two far-display checks (~97), trap/door/bars/objects/hide tests | ~160 | ~50 | one combined check per cell with the cached hero-senses word; summary-bit tests |
| dispatch after the move: distfleeck recalc (rn2(5)), find_offensive (~51), attack tail | ~100 | ~45 | per-monster offensive-item bit kept at minvent writers -> no walk; draw kept |
| RNG (~3.3 draws; modulo division stays for exactness) | ~70 | ~70 | essential |
| inlined helpers (distmin, dist2, Is_rogue_level, findgold...) | ~100 | ~30 | hoist per-turn constants |
| total per fast turn | ~1,450 | ~490 | ~3x fewer instructions; at IPC ~3 ~160 cycles |
S1 total: fast turns 34% -> ~11%; movemon pass + per-actor checks 4.2% -> ~2%; mcalcdistress 2.1% (~72 instr per monster visit:
moves % 20 per monster, were_change call, branchy timeouts) -> ~0.8%; old path (m_move + mfndpos_masked + dog_move, ~6% for ~14% of
moves) -> ~3% by moving unicorns (NOTONL avoidance) and fleeing monsters onto the kernel; muse/combat ~2% -> ~1.5%; mcalcmove draws and
the rest ~5% -> ~4%. Sum ~53% -> ~22%.

## 3. How one subsystem is done (the method, in order)
1. BOUNDARY. Write down the subsystem's entry points, every piece of state it reads, everything it writes, the RNG draws it makes
   and the calls it makes into other subsystems. The boundary is where exactness is checked.
2. TRACE. A trace build records, for every call on the mature corpus, the boundary inputs and outputs (including each RNG value
   consumed, in order). Millions of records; replayable without the engine. (Precedent: the derive-replay bench, the MT2 trace.)
3. OFFLINE KERNEL BENCH = the floor measurement. Implement the new kernel as a pure function of the recorded inputs; check its outputs
   against every trace record (bit-exact) and time it in a loop over the trace (cycles/call). Iterate here: seconds per try instead of
   a 30-minute stage, and the cycles/call it reaches IS the measured floor of the new design for the decision part.
4. GATHER / APPLY. In the engine, the kernel becomes: gather inputs from state -> decide (the benched kernel) -> apply outputs. Gather
   and apply are measured in-engine; keeping them cheap is a data-layout question (summaries maintained at writers, with oracles).
5. SHADOW. CG builds run the old code and the new kernel side by side on every call and compare outputs and draw sequences (as the
   SEL/VCS/MOVERS oracles do); the old code keeps the effects until the shadow is clean on the whole corpus.
6. SWITCH AND GATE. Effects move to the kernel; 8-game/128-game hashes, gates, corpus; PGO A/B on a P-core AND an E-core, 3 reps;
   hardware counters must explain the gain; whole box at consolidation (>= 4 reps there: all-core runs vary by up to 2%).
7. LAND. One live 1B seed under gdb; commit to the backup branches; next subsystem.
Rules carried over from calibration: price before building from callgrind execution counts (extra instructions per mispredict removed
< ~30); prefer removing whole units of work; fixed-width code sized to the typical count, not the maximum; scheduling claims from
the trainer pool only.

## 4. Sequence, budgets and gates
| step | subsystem slice | now | target | gate to continue | stop condition |
|---|---|---:|---:|---|---|
| 0 | build target (x86-64-v2 / v3: POPCNT, BMI, AVX2) | baseline | measured | exact + faster on P and E cores | slower or not exact |
| 1 | S1a fast monster turn (dispatch + fast move) | ~530 cyc/turn, 34% | ~150 cyc/turn, ~10% | offline kernel <= 120 cyc/call on the trace; in-engine turn <= 250 cyc | offline kernel > 250 cyc/call: thesis wrong, re-plan |
| 2 | S1b movement passes + per-turn monster upkeep (movemon, mcalcdistress, mcalcmove, dmonsfree) | ~8% | ~4% | | |
| 3 | S1c old-path species onto the fast path (unicorns, dwarves, ~14% of moves at 2-3x cost) | ~6% | ~2% | | |
| 4 | S2 observation (packer + fill_obs + status line; incremental from dirty sets) | ~15% | ~5% | obs hash equal every step | |
| 5 | S3 vision + display (bitset could-see, changed-cell updates) | ~10% | ~5% | could-see/in-sight arrays equal every recalc | |
| 6 | S4 turn loop + hero, S6 libc out of the step path | ~13% | ~6% | | |
| 7 | S5 RNG refill | 4.5% | ~3% | identical stream | |
Sum of targets: ~55-60% of today's cycles removed = 2.2-2.5x per core if every line lands; at today's capture rate ~1.6-1.9x.
Each step ends with the whole-box scoreboard number.

## 5. Next actions (in order)
1. Step 0: build the current engine at -march=x86-64-v2 and -march=x86-64-v3 (PGO), gates + P/E-core A/B. Cheap; removes the libgcc
   popcount calls everywhere and may help globally.
2. S1a boundary document from the code (inputs/outputs/draws/calls of dochug_fast + m_move_fast), then the trace build and the offline
   kernel bench for the plain-window, no-object-search case first (the most common fast move), measuring cycles/call.
3. In parallel, S1a quick items already priced positive from tonight's map (they are kernel parts, not detours): track-hit
   j-masks from the trackmask loop (-29 instr/move), single hero-guess per turn when the hero is plainly visible, per-monster
   carried-item summary to skip find_offensive / curr_mon_load walks.

## Appendix: tonight's ledger (v2.2a -> v2.3f, all exact)
v2.2a dmonsfree skip +1.53% | v2.2b movers branchy -1.24% (reverted) | v2.2c movers branch-free +0.61% | v2.3a gather SIMD +2.34% |
v2.3b fixed-width selection -4.5% (reverted) | v2.3c selection SIMD reduction +1.27% | v2.3d small batch +1.10% | v2.3e could-see reuse
+0.27% | v2.3f Bresenham branch-free +0.40% | packer PB row scan -0.8% (dropped), PA+PC ~+0.2% (needs a clean re-measure).
P-core 39,978 -> 42,410 (+6.1% tonight); E-core 28,117 (v2.3c) -> 28,571 (v2.3f).

## Morning queue prepared (00:10-00:45, text only while the overnight queue ran) — morning/
S1 code-level items as patch scripts on the v2.3f source (each also applies alone on top of e1+e6; all five together compile with no
new warnings in plain, x86-64-v3, CG and TRACE builds):
| item | change | est. instr / fast turn | exactness check |
|---|---|---:|---|
| elig | status bytes = one 32-byte masked vector compare (AVX2) / two SSE2; species word by mnum | -40..-50 | CG slow-vs-fast + MT2_MNUM_MISMATCH |
| win | (nonrock,occupied) and (bad,door) adjacent: two 2-lane extractions instead of four; bad kept by its 5 writers; squeeze/worm by bit algebra (checked on all 512 windows) | -50..-68 | BADCOL_ORACLE, gates, corpus |
| fo | find_offensive: inline none-case (peaceful/animal/mindless/handless), temple pre-test before in_your_sanctuary, off-line lined_up inline | -25 | gates, corpus |
| sc | search callees: touch_artifact non-artifact inline, onscary with the scare-scroll pile bit, can_carry with the per-species max load | -30 | ONSCARY_ORACLE, gates, corpus |
| cm | mcalcmove arithmetic per (species, mspeed) table, draw kept | -10 (per monster per turn) | MCM_ORACLE |
| mi | likes thresholds without idiv (load*100 < k*maxload); castmu loop only for SPW_CASTER species | -5 + idiv latency | gates, corpus |
Driver morning/run.sh: base = src_base + BASE_PATCHES (overnight winners) with BASE_FLAGS; per item CG build + oracle run, PGO,
gates/corpus/hash, A/B P x3 + E x2; combine items exact and positive on both cores; then box x4, pool 0/350 us, early-game regimes,
counters, callgrind atlas of the combination. Per-call facts used (callgrind, per fast move): find_offensive 0.72 calls x 74 instr;
in_your_sanctuary 0.23 x 40; onscary 0.23 x 102; can_carry 0.27 x 82; touch_artifact 0.27 x 32; newsym 0.35 x 150; worm_cross 0.11 x 41.
Search census (old): 38% of fast moves search, about half find a target -> the "skip the gather" item is worth less than budgeted.

## Overnight results (2026-10-16 02:46; all exact: gates 5/5, corpus 0 diffs, 8-game hash) and decisions
| item | P-core | E-core | counters (P, per step) | decision |
|---|---:|---:|---|---|
| e1 fixed track loop + j-masks | +0.79% | +0.63% | cycles -0.8%, instr +0.7%, mispredicts -3.3%, DSB misses -7% | KEEP (morning base) |
| e6 skip second set_apparxy | +0.06% | -0.30% | instr -0.2%, mispredicts +2.5% | REVERT (the new test mispredicts) |
| x86-64-v3 + hardening off (v3hard) | +2.16% | +2.36% | cycles -2.1%, instr -3.0% | KEEP (morning base flags) |
| x86-64-v3 alone (step 0) | +2.17% | +1.67% | cycles -2.1%, instr -2.1% | superseded by v3hard |
| hardening off alone | +0.98% | +0.98% | instr -0.9% | in v3hard |
| -march=native | +1.82% | +1.23% | l1i misses +5.7% | REJECT |
| packer PA+PC (harness header) | +0.33% | | | trainer-header candidate |
Whole box (24 workers, zero latency, 4 reps): base 790K, x3 812K (+2.8%), v3hard 813K (+2.8%), v3e1e6 815K (+3.1%). Trainer pool
harness: rt0 572K -> 589K (+3.0%), rt350 502K -> 512K (+1.9%). Rotation (games per core in turn, P-core): A=1 51.3K, 2 49.2K, 4 46.9K,
8 44.5K, 16 42.3K, 32 40.3K, 64 39.5K (cache pressure: one game at a time is 21% faster than 16). Core sets: 8 P-cores 385K (48K each),
16 E-cores 505K (31.6K each), 24 threads 799K, 32 threads 838K.
Game-age regimes (callgrind, instructions per agent step): steps 0-512 144K, 512-2048 248K, 2048-4096 334K, 8192+ 323K. Early games
spend relatively more in the packer (9.3%), vision (~10%), nh_timeout (2.9%), dosearch0 (2.4%), newsym (2.8%); monster AI is ~25%.
Turns per step: the mature corpus advances ~7 game turns per agent step (229K turns in 32,768 steps), so per-turn work is large:
nh_timeout ~590 instr/turn, mcalcdistress ~1.2-2K/turn, mcalcmove loop ~67 monsters x ~24 instr/turn, dosearch0 ~490/call (8.5/step).
Topdown (P-core, v2.3f): retiring ~37%, bad speculation ~19%, frontend ~33% (MITE 15%, DSB switches 6%, icache 3.9%, LCP 2.5%),
backend ~11% (memory ~3.5%). E-core: retiring 43%, bad speculation 22.5%, frontend 22%, backend 12%. BOLT was tried 2026-10-14 (-3.5%).
Morning queue launched 02:48 on base = v2.3f + e1, x86-64-v3 + hardening off: part 1 = elig win fo sc cm mi; part 2 (run_part2.sh,
per-turn items) = ds (dosearch0 inert-neighbourhood precheck, hid column mask), to (nh_timeout 4-prop idle skip), md (mcalcdistress
timers one masked load), mm (movemon Conflict via the cached hero word); then the morning scoreboard (base vs final).

## Morning results (2026-10-16 06:41; every item exact: new oracles silent, gates 5/5, corpus 0 diffs, hashes)
Base = v2.3f + e1, x86-64-v3 + hardening off (P 43.3K, E 29.2K). Items vs base (P x3 / E x2):
| item | P | E | decision |
|---|---:|---:|---|
| elig (vector status compare, mnum) | +0.23% | +0.00% | kept (marginal) |
| win (2-lane window extraction, kept bad word, squeeze/worm algebra) | +1.24% | +0.29% | kept |
| fo (find_offensive cheap exits) | +1.09% | +0.35% | kept |
| sc (search callees inline, scare-scroll pile bit) | +1.39% | +0.74% | kept |
| cm (mcalcmove table) | -1.45% | -2.24% | REJECTED |
| mi (likes without idiv, caster bit) | +1.04% | +0.22% | kept |
| combination elig+win+fo+sc+mi = v2.4a | +2.58% | +0.89% | LANDED in the kernel tree (mt2/source), PGO lib engines/mb_all |
Part 2 on v2.4a: ds (search precheck) -0.57/-0.55, to (timeout 4-skip) +0.35/+0.91 alone but -0.00/+0.08 in combination,
md (timer mask) -0.21/+0.40, mm (Conflict via hero word) -0.26/-0.39 -> none landed.
v2.4a vs base: counters cycles -2.6%, instructions -3.1% (-3.75% with to), mispredicts -0.4%; whole box 815K -> 834K (+2.3%);
trainer pool 590K -> 595K at 0 us (+0.9%), 519K -> 520K at 350 us (+0.2%); early windows: steps 0-512 +1.0%, 512-2048 +2.1%.
Running total on one P-core (mature, rot16): landed 31.2K -> v2.3f 42.4K -> v2.4a 44.4K (+42%); whole box 608K -> 834K (+37%).
Lessons: (1) individual gains do not add (sum of item P gains 5.0%, combination 2.6%): judge by the combination. (2) A new test placed in
front of cheap per-turn work loses (e6, ds, mm, md): the test mispredicts or costs about what it saves. (3) The profiled build compiles
benchmark-hot code as cold: in mcalcmove (~470 calls per step) the PGO build keeps idiv/div for the constant divisors where the plain
-O3 build multiplies; the profile workload (Sept score/depth replays, 8 games each) does not match the mature corpus. 07:00: PGO
workload experiment queued (pgow/: mix / bench-only / hot-bb-count-ws-permille=999 vs the current profile).

## PGO profile experiment (2026-10-16 07:36, v2.4a source, all exact)
| profile | P mature | E mature | P 0-512 | P 512-2048 | box |
|---|---:|---:|---:|---:|---:|
| mix (old + 64 unseen benchmark-corpus games) | -0.04% | +1.04% | -0.28% | -0.23% | -0.05% |
| bench (64 unseen benchmark-corpus games only) | -0.43% | +0.02% | +0.98% | -0.38% | -0.13% |
| hot (old profile, --param=hot-bb-count-ws-permille=999) | +0.71% | +2.11% | +0.74% | +1.01% | +1.12% |
The profiling workload is not the issue (matching it to the benchmark changed nothing); the hotness threshold is: with the default
(990) code outside the top 99% of profiled execution is compiled for size. 999 is +1.1% on the box at +10% text size. (mcalcmove keeps
its divides in every variant, so that symptom has another cause; the gain is spread over many functions.) Round 2 (pgow/run2.sh):
1000 and 999 + -fprofile-partial-training against 999.
Round 2 vs 999: 1000 = P +0.13% / E -0.26% / box -0.19% (no); 999 + -fprofile-partial-training = P +0.54% / E +0.26% / early +0.5% /
box +0.66% (KEEP). Session final engine = v2.4a source + PGO flags "-march=x86-64-v3 -fno-stack-protector -fcf-protection=none
-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection --param=hot-bb-count-ws-permille=999 -fprofile-partial-training"
(engines/pw_h999pt, 811a7ac2): P-core 44,918 (v2.3f 42,376: +6.0%; landed 31,211: +43.9%), E-core 30,160 (+5.6% vs v2.3f), whole box
850K (790K: +7.6%; landed 608K: +40%), early windows 86.0K (0-512) / 57.7K (512-2048). Preserved locally (not pushed): fast-nle backup
1c0656e47 (engine source v2.4a), pufferlib backup e4c6c0b3 (documents, queues, patch scripts). Landing still needs one live 1B seed
under gdb and the trainer's engine build adopting the flags.

## Where the 2x stands after night 1 (honest)
+6% per P-core and +7.6% on the box in one night of exact work; at ~5%/night with diminishing returns the micro-item route needs 10+
nights. v2.4a's instruction profile: monster AI ~50% (fast turn ~1,250 instructions vs ~200 essential), observation ~11%, vision+display
~7%, per-turn upkeep ~7%, RNG 3.5%; cycles ~37% retiring, ~19% mispredicts, ~33% frontend. A 2x needs ~50% of cycles gone, which only
structural rewrites can reach: S1 kernel (monster records as SoA + one decision kernel, the C5 trace and the offline bench first),
S2 incremental observation from engine dirty sets, S3 bitset vision. The trainer pool harness gains less than the box (morning: +0.9%
at 0 us, +0.2% at 350 us), so training throughput is partly bound outside the engine.
