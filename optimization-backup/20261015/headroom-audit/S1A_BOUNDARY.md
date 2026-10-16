# S1a boundary: the fast monster turn (dochug -> dochug_fast -> m_move_fast), from the v2.3f source (2026-10-15 23:45)

Entry: movemon -> dochugw -> dochug: `if (nh_mt2_fast && mt2_eligible(mtmp)) return dochug_fast(mtmp);`
Eligibility (mt2_eligible_fast): status words clean (not tame/shk/priest/guard/wiz/worm, no strategy, not asleep/fleeing/confused/
stunned/trapped/eating, can move and see, not hidden/mimicking, not a shapechanger), not u.ustuck, species not SPW_MT2_NOFAST,
hero state not "bad" (swallowed, underwater, hallucinating, conflict, reflecting, hidden, mimicking), Chebyshev distance to hero > 1.
~87-115 calls per agent step on the mature corpus; ~34% of all cycles; ~500 cycles and ~1,450 instructions per call (IPC ~2.9;
corrected 00:10 from callgrind per line + inclusive callees: the turn does ~3x the work it needs, it is not stall-bound).

## Reads (state the kernel needs)
| group | fields |
|---|---|
| monster | data (species -> nh_spw word, nh_spw_maxload), mx, my, mux, muy, mtrack[4], mpeaceful, mflee, mconf, mcansee, minvis, mspec_used, minvent (load, gold, offensive items), weapon_check, mundetected |
| hero | u.ux, u.uy, Invis, Displaced, Upolyd, uswallow, ustuck, Underwater, Conflict, uwep (Excalibur), invent (gold), youmonst.data (rocks) |
| map summaries | move_columns[omx-1..omx+1]: special, door, pile, trap, gas, nonrock, occupied, obj; nh_move_objcat (search box); NH_SUMMARY move_obj_present / move_trap_present |
| map tiles | lit (should_see), rmflags of door cells, TYP_AT at destination (door, iron bars) |
| level | has_temple, shortsighted, Sokoban, rogue level, head_engr, n_regions, shop rooms (mt2_in_shop) |
| vision | couldsee(omx, omy), cansee(new position), viz bits for the two far-display checks |
| tracks | nh_track_near + gettrack (hero's track, when the monster cannot see the hero) |
| objects | floor objects in the search box (fobj index / per-cell category bytes) |

## RNG draws (order is part of the boundary)
Always: distfleeck before the move: rn2(5); after the move: rn2(5) (far: the dispatcher's out-of-range shortcut draws the same rn2(5)).
Conditional, in code order: hide-under rn2(10) | Invis-and-seen rn2(11) | random approach rn2(3) | peaceful rn2(10) | lined_up Upolyd
rn2(25) | shop rn2(25) | track rn2(4*(cnt-j)) per matching track entry until nonzero | appr 0 reservoir rn2(++chcnt) | minvis rn2(3),
leprechaun rn2(2), wanderer rn2(4), blind rn2(4) in the dispatcher's movement test | post-move hideunder rn2(5) | find_offensive
Reflecting rn2(2) | attack tail (mattacku) | cuss rn2(5). Census: ~3.3 draws per fast move.

## Writes
monster: mux/muy (set_apparxy), mx/my, mtrack shift, mstate bits, mflee/fleetim (monflee via distfleeck), weapon_check (wield),
mundetected (hideunder), mspec_used (castmu); map: level.monsters + occupancy bitmap (remove/place), door state (rare), floor
objects (pickups: rare); engravings (wipe_engr_at); globals: tbx/tby (lined_up), m.offensive/defensive/misc (muse), notonhead,
nh_mt2_hero_valid; display: nh_newsym_moved_far(old), nh_newsym_moved_far(new), newsym (hide, invisible, door).

## Calls out (other subsystems)
set_apparxy x2, distfleeck x2 (onscary, in_your_sanctuary, monflee), find_defensive/find_misc (near), mon_wield_item (near), castmu
(near), curr_mon_load, lined_up, mt2_in_shop, gettrack, findgold, box gather + can_carry/onscary/touch_artifact/searches_for_item,
monhaskey (doors), cant_squeeze_thru, worm_cross, mintrap (trap at destination), mpickstuff/mpickgold/meatmetal/meatobj, hideunder,
newsym, nh_newsym_moved_far x2, find_offensive (after every move), mattacku, wormhitu, quest_talk, cuss.

## The common case (what the kernel must make cheap)
Plain window (no special/pile/trap/gas cell in the 3x3, no temple, not Sokoban), appr != 0, no object of interest in the search box,
destination not a door/trap/bars, monster not visible to the hero or plainly visible, no offensive items carried. Everything else is
a rare branch that leaves the kernel for the existing code (as the fallback window path does today).

## First offline slice (TRACE + BENCH)
Inputs per call: omx, omy, the 3 columns' masks (special|pile|trap|gas, door, nonrock, occupied), origin/door rmflags when a door is in
the window, spw word, appr, goal (gx, gy) after track/search, mtrack[4], cnt-dependent track draws (the RNG values consumed), flags
(can_open, doorbuster, amorphous, nodiag). Outputs: cand mask, cnt, chosen position, chi, mmoved, draws taken.
Bench: compact window + selection + execution kernel over >= 1M recorded calls; bit-exact against the trace; cycles/call measured.
Gate: <= 120 cycles/call for this slice (today the same phases cost ~0.5 x 430 = ~215 cycles in-engine).
