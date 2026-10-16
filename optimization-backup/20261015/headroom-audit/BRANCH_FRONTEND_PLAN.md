# Branch prediction + pipeline slots program (opened 2026-10-15 19:30 at the user's request: "fundamentally fix the branch
# prediction and slots issues"). Engine: v2.2a PGO (39,978 rot16), mature 256-game benchmark, debug twin ea926869.

## Map (measured)
Topdown L2: retiring 34.2% (light 32.7, heavy 1.5) | branch mispredicts 22.7% | machine clears 0.4% | fetch latency 16.6%
(branch resteers ~9.2, icache 3.9, LCP 2.4, DSB switches ~6.6, ms 0.9; L3 multiplexed) | fetch bandwidth 16.5% (MITE 13.8, DSB 7.4)
| core bound 7.3% | memory bound 2.3%. => mispredicts + their resteers ~ 1/3 of all slots; memory is not a problem.
Branch census (precise br_misp_retired + br_inst_retired.cond, period-weighted; bf_branches.txt): 52K conditional branches and
~1,630 mispredicts per agent step (3.1%); top 60 sites = 35% (long tail); 19% outside libnethack (packer). By function: fast move 27%
(incl. box gather 6.3%), movemon 7.8%, vision 10.5% (recalc 3.7, left 3.4, right 3.4), mfndpos_masked 3.2%, far display check 1.9%.
Front end (precise L1i/DSB misses): fast move 14% / 21%, m_move 5% / 4.5%, moveloop 4.8% / 4%, flush_screen 2.6% / 2.4%, dosearch0.
Footprint (callgrind, measured window): 360K instructions per step; 50% in 6 KB, 90% in 48 KB, 99% in 146 KB of code (L1i 32 KB);
fast move 22 KB touched (33% of instructions); string ops in the step path (strcmp/printf/strstr/vfscanf) ~6K instructions + ~15 KB.

## Branch classes and the idiom for each (exact transformations only)
B1 variable-trip loops over small bitsets/lists (box gather cells, window `while (cand)`, selection `for i < cnt`, worm/door loops):
   fixed-width branch-free processing (SIMD masks over the 11-column box, table-driven 9-bit window decode, unrolled masked loops).
B2 skip tests in walks over every monster (movemon movement test ~90 misp/step, somebody_can_move, mcalcdistress, dmonsfree):
   branch-free compaction (store always, advance by predicate) into small arrays, iterate the compact array.
B3 rare data-dependent conditions (track test, door rules, far-display waslit/sense chain, dochug status/hero words):
   precomputed summary bits so the hot path tests one well-predicted condition; branch-free selects where both sides are cheap.
B4 RNG outcomes (rn2 decisions): essential; keep draws, make the consumer branch-free (cmov) where possible.
Front end F1: hot/cold split of the fast move by measured per-line execution frequency (cold, noinline rare rules); F2: remove string
ops from the step path; F3: LCP instructions (imm16 on short fields) in hot code.

## Rules (from calibration)
Price one removed execution and the added bookkeeping BEFORE building; bookkeeping must be branch-free. Every change: exactness gates
(8-game hash, quick gates, oracle where a structure is maintained, rot16 hash, 16.7M corpus) + PGO A/B 3 reps + host counters
(mispredicts/step, instructions/step, cycles/step); keep only if exact and faster with the counters explaining why.

## Order
1. B2 movemon movers, branch-free bookkeeping (v2.2b infrastructure; price: -~2K instr and -~80 misp per step vs +~1.1K instr).
2. B1 box gather SIMD cell selection (6.3% of mispredicts, 12% of fast-move cycles).
3. B1/B3 window decode + selection (while(cand) 2.6%, selection loop 1.5%, track test 3.7%).
4. F2 string ops out of the step path; F1 fast-move hot/cold split; B3 far-display summary; vision (10.5% of mispredicts) last.

## Results
1. v2.2c movers (B2): KEPT +0.61% PGO; mispredicts -59/step (-3.5%), instructions +0.55%, DSB misses +4.4%. Running total vs landed
   fastnle_ade 31,211: 40,217 (+28.9%).
2. v2.3a box gather (B1): KEPT +2.34% PGO; mispredicts -116/step (-7.1%), instructions +0.35%, cycles -2.1%. Total 41,169 (+31.9%).
3. v2.3b selection fixed-width (B1/B3): REVERTED, -4.5% plain (9 slots vs mean 2.56). Redesign: SIMD reduction (first-argmin /
   last-argmax over valid slots) only if priced under ~30 extra instructions per mispredict removed.
4. v2.3c selection as SIMD reduction (B1/B3): KEPT +1.27% PGO (pred +1.6%); exact (SEL oracle 0). Total 41,658 (+33.5% vs landed).

## User: "do all of them" (21:00) -> queue and pricing decisions
- v2.3d small batch (stage running): status-word OR, eligibility AND, far-display single test, fill_obs inventory state/true glyphs
  branch-free (winrl.cc 691-742 = 3.7% of mispredicts), window NODIAG mask + single diagonal-door test (1381 = 1.5%).
- v2.3e vision reuse of the could-see scan (stage chained): key (ux, uy, nh_vis_epoch), copy of bytes + row bounds, VCS oracle.
- DROPPED by pricing: nle_weight select (the shuffled-appearance fallback branches on the same flag inside: the mispredict moves,
  it does not leave); vision update-loop bitmask classification (every visible cell still needs seenv/IN_SIGHT and newsym must keep
  its order because hallucination draws the display RNG inside it: ~+6K instructions/step for ~50 mispredicts = ~120 per mispredict).
- Packer: the census lines are diffuse (top 1.24%); a per-line instruction census (callgrind, current header headers_p) decides
  whether the packer is a waste item (24.8K instructions/step) rather than a branch item.
