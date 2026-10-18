# Where cold mature steps miss (2026-10-18)

Source: host perf PEBS recording of the box harness (replay_sched6, pk_lg engine, 2048 champion games x 24 workers, frames 10240+) at a
450 us mock round trip vs 0 us (rec_rt450/rec_rt0, 2026-10-18 01:14). L3-missing loads rise 12.2x and L2-missing loads 16x with the round
trip. Sample IPs mapped to source lines with a -g twin of pk_lg (6,006 of 6,063 symbols code-identical; m_move_fast and 56 others differ
slightly, marked ~) via llvm-symbolizer; harness lines via its own debug info. Attribution is by code line (structure inferred from the line).
Full table: memmap_lines_rt450.txt (lines2.py).

L3-miss share at rt450 by data structure (harness-only sites 2.6% excluded from conclusions):
| structure | share |
|---|---|
| player inventory: obj chains + per-step inventory_ vector (incl. its std::string destruction, 7.3%) | ~31% (23.9% obj lists + ~7% strings) |
| monsters + movement (struct monst, move summaries, m_move_fast) | 16.2% |
| other (malloc/free, coroutine switch, misc engine) | 14.3% |
| level map / display (levl, glyphs, newsym) | 9.8% |
| RNG state (isaac64 4 KB per game, refill) | 7.7% |
| tty / window / input state | 5.3% |
| env packer / action mask (pufferlib nethack.h) | 5.2% |
| vision arrays | 3.9% |

Concentrated target: the inventory. update_inventory_method() rebuilds a std::vector<rl_inventory_item> (two std::string per item) on every
inventory callback and clear()s it (the 7.3% site is that destruction) even though training never binds inv_strs (strings are empty);
fill_obs walks the invent chain every fill for inv_state and reads objects[otyp] (5.7% + 1.8%). Candidate exact fixes: (a) when inv_strs is
unbound, fill the glyph/letter/oclass caches straight from the obj chain without the vector; (b) cache inv_state behind a dirty flag
(riskier: identification/BUC knowledge can change without an inventory callback). Everything else is spread over many structures.

## Correction (same day): rank by cycles, not misses
Fix 1 (skip the inventory vector) was exact but worth only +0.7% in the trainer (+0.15% box): the destruction's misses stream through
contiguous memory and overlap. Ranked by extra cycles per step at rt450 vs rt0 (memmap_cycles_rt450.txt; +62K cycles/step, 89K -> 151K):
monster movement family ~36% (m_move_fast 23%, spread over dozens of lines), fill_obs inventory-state walk (winrl.cc:688-694) ~11%,
display/vision ~8%, command/tty/strings ~5%, RNG refill 2.5%, inventory vector 1.4%. Pointer-chasing walks (obj chains, monster lists,
object piles) are what stall. The cold cost is spread; the largest single target is the fill_obs inventory-state walk (~6% of step cycles).

## Inventory prefetch verdict (2026-10-18)
pk_invpf exact; box +0.85%, trainer -0.1% (651.4K vs 650.6K, 3 reps each). Not kept. Latency hiding on inventory misses is under 1%, so replacing the linked lists with arrays alone will not pay; the lever is touching fewer objects per step.

## Engine size and coverage (2026-10-18)
Repo engine source ~380K lines (src 200K, include 26K, win 79K of which win/rl+tty 9.9K, sys 68K of which sys/unix 1.8K, util 10.6K).
Compiled into libnethack.so: 136 files, 210K lines, 4.83 MB machine code, 5,474 functions.
Executed in the callgrind box workload (cg_best4, 64 games x 512 steps after 4096 warm): 1,413 functions (26%), 2.54 MB code (53%).
Top 10 functions = 77% of engine instructions, top 25 = 91%, top 100 = 99%, top 400 = 100%.
By file: monmove.c 49.6%, mon.c 13.1%, isaac64.c 4.6%, display.c 3.8%, vision.c 3.6%, everything else < 1.5% each.
