"""unfo: removes v2.4a item fo from the kernel tree (live divergence at epoch 31 of the 150-epoch live digest run): the
nh_find_offensive_none() stub in dochug_fast, the inline temple test and the inline lined_up() geometry in find_offensive()."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, new, old):
    p = s / rel; t = p.read_text(); assert t.count(new) == 1, (rel, t.count(new), new[:80]); p.write_text(t.replace(new, old))
edit('src/muse.c', '''/* fo: find_offensive() for a peaceful, animal, mindless or handless monster */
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

''', '')
edit('src/muse.c', '''    if (nh_hero_in_temple() && in_your_sanctuary(mtmp, 0, 0)) /* fo */
        return FALSE;''', '''    if (in_your_sanctuary(mtmp, 0, 0))
        return FALSE;''')
edit('src/muse.c', '''    if (!Upolyd) { /* fo: off the lines lined_up() stores tbx/tby and fails without a draw */
        int dx = mtmp->mux - mtmp->mx, dy = mtmp->muy - mtmp->my, ax = abs(dx), ay = abs(dy);
        if (!((dx || dy) && (!dx || !dy || ax == ay) && (ax > ay ? ax : ay) < BOLT_LIM)) {
            tbx = dx;
            tby = dy;
            return FALSE;
        }
    }
    if (!lined_up(mtmp))''', '''    if (!lined_up(mtmp))''')
edit('include/extern.h', 'E boolean NDECL(nh_find_offensive_none);\n', '')
edit('src/monmove.c', '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat))
                            || ((mtmp->mpeaceful || (nh_spw[mdat - mons] & (SPW_ANIMAL | SPW_MINDLESS | SPW_NOHANDS)))
                                ? nh_find_offensive_none() : find_offensive(mtmp)))) /* fo */
                break;''', '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat)) || find_offensive(mtmp)))
                break;''')
print('unfo applied')
