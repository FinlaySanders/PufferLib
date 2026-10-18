"""fl: far-lane trims of the fast turn (93.5% of fast moves are by monsters with dist2 to the believed hero position > BOLT_LIM^2).
(1) dochug_fast's pre-move distfleeck() for such a monster is its rn2(5) and three zeros (the same shortcut the code already uses
after the move): inrange is false, so nearby is false, sawscary needs nearby or a shopkeeper/priest (excluded by eligibility), and
scared is 0. (2) should_see tests dist2 <= 36 before couldsee() and the two lit tests: all three are pure. (3) the object search's
boulder test reads the pile summary bit (move_pile & 1 = a boulder in the pile, kept by nh_pile_update) instead of walking the pile."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); c = t.index('\nm_digweapon_check(')
fm = t[a:b]; dc = t[b:c]
def one(s, old, new, n=1):
    assert s.count(old) == n, (s.count(old), old[:90]); return s.replace(old, new)
dc = one(dc, '''    distfleeck(mtmp, &inrange, &nearby, &scared); /* not adjacent: nearby = scared = 0; inrange feeds the wield block */''',
         '''    if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) > (BOLT_LIM * BOLT_LIM)) { /* fl: out of range, distfleeck() is its draw and three zeros */
        (void) rn2(5);
        inrange = nearby = scared = 0;
    } else
        distfleeck(mtmp, &inrange, &nearby, &scared); /* not adjacent: nearby = scared = 0; inrange feeds the wield block */''')
fm = one(fm, '''    should_see = (couldsee(omx, omy)
                  && (NH_TILE(gx, gy).lit || !NH_TILE(omx, omy).lit)
                  && (dist2(omx, omy, gx, gy) <= 36));''', '''    should_see = ((dist2(omx, omy, gx, gy) <= 36) /* fl: pure terms, the cheap one first */
                  && couldsee(omx, omy)
                  && (NH_TILE(gx, gy).lit || !NH_TILE(omx, omy).lit));''')
fm = one(fm, '''(SPWQ(ptr, SPW_THROWSROCKS, throws_rocks(ptr)) || !sobj_at(BOULDER, xx, yy))''',
         '''(SPWQ(ptr, SPW_THROWSROCKS, throws_rocks(ptr)) || !(NH_SUMMARY(xx, yy).move_pile & 1U)) /* fl: boulder pile bit */''', 2)
t = t[:a] + fm + dc + t[c:]
p.write_text(t)
print('fl applied')
