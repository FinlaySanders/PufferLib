# NetHack engine headroom audit (opened 2026-10-15)
Goal (user): be confident we have the fastest NetHack possible; find the visible headroom AND the headroom not yet identified.
Baseline: monster-turn v1.9 (fast-nle backup ea41da3bd), PGO, packer headers_p; rotation-16 harness 37.9K steps/s per P-core.
Measurement only in this phase: no engine changes until every part of the step has a bound.

Lenses (each a table here):
L1 structure: whole-step callgrind (v1.9 + headers_p packer): calls per agent step, cost per call, inclusive share for every
   function above 0.5%; groups: monster turn / per-turn bookkeeping / hero turn / vision / display / obs refresh / packer / harness.
L2 cycles: harness-level rdtsc split per agent step (execute / prompts / obs refresh / pack / reset) + the engine CG census.
L3 no-effect census: for each hot routine, the fraction of calls whose work changes nothing observable or stored
   (newsym, flush_screen, vision update loop, fill_obs rows, packer bytes, mcalcdistress per monster, nh_timeout, dosearch,
   movemon skips, object searches that find nothing, mfndpos fallbacks...). This is where unidentified headroom shows up.
L4 speed of light: essential work per event (state read/written, RNG draws, decisions) vs measured cost per event.
L5 multiplicity: game turns per agent step by action, monster moves per turn, engine calls per step (fixed by game semantics
   unless exact) and the rotation/cold-cache tax (perf_rot: cycles per kinstr 350 -> 434 from rotation 1 to 16).
Output: ranked headroom map (bound, confidence, exactness risk, effort) and the next build program.

## FIRST-PASS RESULTS (2026-10-15 14:25; v1.9 PGO engine, headers_p packer, rotation 16, P-core 2)
L2 harness split (TSC per agent step, 39.8K steps/s): engine (execute 84.3% + prompts 3.9% + obs refresh 3.1%) = 91%,
packer 7.5%, rest <1%, harness loop ~4%. (Earlier "15-20% outside the engine" estimate was wrong.)
Host perf (35-40 s windows): IPC 2.26; TOP-DOWN retiring 34.2% | frontend 34.1% | bad speculation 22.0% | backend 9.6%.
Mispredicts 5.2/kinstr, resteer cycles 9.1%; uops via legacy decode (MITE) 43% vs DSB 57%; L1i misses 12/kinstr, icache data
stalls 4.0% of cycles; LCP stalls 2.1%; LLC misses negligible.
Per-function shares (cycles / mispredicts / DSB misses / L1i misses): m_move_fast 31.8 / 36.7 / 23.6 / 13.8; packer 5.8 / 6.6 /
8.9 / 5.4; movemon 5.9 / 8.4 / 5.8 / 4.3; dochug (+fast+eligibility inlined) 4.7 / 4.6 / 3.7 / 3.3; mfndpos 3.5 / 3.4 / 3.0 / 4.0;
isaac64 refill 3.5 cycles; fill_obs 3.3 / 4.8; vision (recalc+left+right) 6.0 / 8.6; moveloop 2.8 / 2.0 / 4.1 / 5.5;
update_blstats 1.9 / - / 2.9 / 3.2; dosearch0 0.8 / - / 3.7; encumber_msg - / - / 1.4.
Code size: m_move_fast 25.2 KB hot + 3.6 KB cold (L1i 32 KB, DSB ~4K uops); samples touch 17 KB of it, 90% within ~9 KB;
~1,000 instructions and 9.2 mispredicts per call, ~550 cycles per call (IPC ~1.8); m_move 12.4+9.3 KB, mfndpos 11.3 KB,
dochug 10.9 KB, moveloop 8.8 KB, packer 8.4 KB.
L1 per agent step (callgrind, 319K Ir, 3,346 mispredicts): 79 fast moves, 9 old-path moves, 93 dochug calls, 10.5 movemon
passes, 171 mcalcmove (one per monster per turn), 102 eligibility tests (77 Ir each), ~530 RNG draws (2.1 ISAAC refills),
69 newsym + 124 far-display checks, 10 flush_screen, 7.5 update_blstats, 26 weight_cap, 12 dmonsfree (unconditional list walk
after every movemon pass), 7 dosearch, 44 wipe_engr_at.

## HEADROOM MAP v1 (bounds are estimates; exact = bit-identical trajectories)
| item | now | plausible after | how | exact |
|---|---:|---:|---|---|
| fast monster move | 32% cycles | 12-15% | compact data-oriented core (hot path << 9 KB, rare rules out of line), branch-free selection/legality | yes |
| movemon loop + dispatch + eligibility | ~11% | ~5% | per-level mover list, eligibility maintained at status changes, cheap skips | yes |
| packer + fill_obs + blstats | ~11% | ~5% | delta packing from dirty sets, no per-step full scans | yes |
| per-turn bookkeeping (mcalcdistress, timeouts, capacity, dmonsfree, search, encumbrance) | ~7% | ~3% | no-effect skips (L3 census to confirm) | yes |
| vision | 6% | 3-4% | light-only reuse, then bitmap rewrite | yes |
| RNG refill | 3.5% | ~2.5% | faster exact ISAAC refill (same stream) | yes |
| front end / speculation (systemic) | 56% of slots | ? | falls out of the items above (smaller hot code, fewer data-dependent branches) | - |
Visible total ≈ 35-40% of step → ~1.5-1.7x; microarchitectural ceiling at 34% retiring is far higher, so the true floor is not near.
NEXT: L3 no-effect census (instrumented), then a fast-move v3 design (cycles budget ~200/move) before any code.
