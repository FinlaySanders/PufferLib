"""sl: sleeping monsters out of sight leave dochug() at once. For a monster that is asleep, can move, has no strategy and is not
the quest nemesis, the original path up to disturb() changes nothing (m_arrival, the wait-mask tests and quest_stat_check() are
no-ops) and disturb() returns 0 before any draw unless the hero could see it within distance 10. So the return happens before the
hero-state cache is dropped: a sleeping monster no longer forces the next fast move to recompute it."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
old = '''    nh_mt2_hero_valid = 0; /* the original path may change hero properties (attacks, theft, engulfing): recompute before the next fast move */
'''
new = '''    if (mtmp->msleeping && mtmp->mcanmove && !mtmp->mstrategy && mdat->msound != MS_NEMESIS
        && !(couldsee(mtmp->mx, mtmp->my) && distu(mtmp->mx, mtmp->my) <= 100)) { /* sl */
#ifdef NH_MT2_CG
        if (disturb(mtmp)) fprintf(stderr, "SL_ORACLE disturb woke a monster the exit kept asleep\\n");
#endif
        if (Hallucination)
            newsym(mtmp->mx, mtmp->my);
        return 0;
    }
''' + old
assert t.count(old) == 1
p.write_text(t.replace(old, new))
print('sl applied')
