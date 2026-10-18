"""fo2 (after unfo): fo again, with the fast turn's species test on the monster's CURRENT form. fo tested nh_spw[mdat - mons],
mdat being the form at the start of dochug_fast(); find_offensive() itself reads mtmp->data, which a trap or item can change
during the move (fo diverged in live training at epoch 31)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new, fn=None):
    p = s / rel; t = p.read_text()
    a = t.index('\n' + fn + '(') if fn else 0; b = t.find('\n}\n', a) + 3 if fn else len(t)
    seg = t[a:b]; assert seg.count(old) == 1, (rel, seg.count(old), old[:80]); p.write_text(t[:a] + seg.replace(old, new) + t[b:])
edit('src/muse.c', '''/* find_offensive() for a monster at distmin >= BOLT_LIM while !Reflecting''', '''/* fo: find_offensive() for a peaceful, animal, mindless or handless monster */
boolean
nh_find_offensive_none()
{
    if (Reflecting)
        (void) rn2(2);
    m.offensive = (struct obj *) 0;
    m.has_offense = 0;
    return FALSE;
}

/* fo: temple_occupied(u.urooms) != 0; in_your_sanctuary() is FALSE otherwise */
static inline boolean
nh_hero_in_temple()
{
    const char *p;
    for (p = u.urooms; *p; p++)
        if (rooms[*p - ROOMOFFSET].rtype == TEMPLE)
            return TRUE;
    return FALSE;
}

/* find_offensive() for a monster at distmin >= BOLT_LIM while !Reflecting''')
edit('src/muse.c', '''    if (in_your_sanctuary(mtmp, 0, 0))
        return FALSE;
    if (dmgtype(mtmp->data, AD_HEAL)''', '''    if (nh_hero_in_temple() && in_your_sanctuary(mtmp, 0, 0)) /* fo */
        return FALSE;
    if (dmgtype(mtmp->data, AD_HEAL)''', 'find_offensive')
edit('src/muse.c', '''    /* all offensive items require orthogonal or diagonal targetting */
    if (!lined_up(mtmp))
        return FALSE;
    helmet = which_armor(mtmp, W_ARMH); /* v1.9: pure, first read below */''', '''    /* all offensive items require orthogonal or diagonal targetting */
    if (!Upolyd) { /* fo: off the lines lined_up() stores tbx/tby and fails without a draw */
        int dx = mtmp->mux - mtmp->mx, dy = mtmp->muy - mtmp->my, ax = abs(dx), ay = abs(dy);
        if (!((dx || dy) && (!dx || !dy || ax == ay) && (ax > ay ? ax : ay) < BOLT_LIM)) {
            tbx = dx;
            tby = dy;
            return FALSE;
        }
    }
    if (!lined_up(mtmp))
        return FALSE;
    helmet = which_armor(mtmp, W_ARMH); /* v1.9: pure, first read below */''', 'find_offensive')
edit('include/extern.h', 'E boolean FDECL(find_offensive_far, (struct monst *));\n',
     'E boolean FDECL(find_offensive_far, (struct monst *));\nE boolean NDECL(nh_find_offensive_none);\n')
edit('src/monmove.c', '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat)) || find_offensive(mtmp)))
                break;''', '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat))
                            || ((mtmp->mpeaceful || (nh_spw[mtmp->data - mons] & (SPW_ANIMAL | SPW_MINDLESS | SPW_NOHANDS)))
                                ? nh_find_offensive_none() : find_offensive(mtmp)))) /* fo2: current form */
                break;''', 'dochug_fast')
print('fo2 applied')
