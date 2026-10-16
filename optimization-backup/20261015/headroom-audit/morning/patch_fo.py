"""fo: find_offensive() cheaper on its common FALSE paths. (1) the fast turn's call for a peaceful, animal, mindless or handless
monster becomes nh_find_offensive_none(): the reflection draw and the two m stores, which is all find_offensive() does before
returning FALSE there. (2) in_your_sanctuary() is FALSE whenever temple_occupied(u.urooms) is 0: the inline room test skips the
call. (3) when !Upolyd and the believed position is not on a line within BOLT_LIM, lined_up() only stores tbx/tby and returns
FALSE (the same predicate as m_move_fast's nh_lined_geom since v2.0): stored inline. All three are pure rewrites."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def patch(rel, pairs):
    p = s / rel; t = p.read_text()
    for old, new in pairs:
        assert t.count(old) == 1, (rel, t.count(old), old[:90]); t = t.replace(old, new)
    p.write_text(t)
patch('src/muse.c', [
    ('''/* find_offensive() for a monster at distmin >= BOLT_LIM while !Reflecting''', '''/* fo: find_offensive() for a peaceful, animal, mindless or handless monster */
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

/* find_offensive() for a monster at distmin >= BOLT_LIM while !Reflecting'''),
    ('''    m.offensive = (struct obj *) 0;
    m.has_offense = 0;
    if (mtmp->mpeaceful || is_animal(mtmp->data) || mindless(mtmp->data)
        || nohands(mtmp->data))
        return FALSE;
    if (u.uswallow)
        return FALSE;
    if (in_your_sanctuary(mtmp, 0, 0))
        return FALSE;
    if (dmgtype(mtmp->data, AD_HEAL)
        && !uwep && !uarmu && !uarm && !uarmh
        && !uarms && !uarmg && !uarmc && !uarmf)
        return FALSE;
    /* all offensive items require orthogonal or diagonal targetting */
    if (!lined_up(mtmp))
        return FALSE;''', '''    m.offensive = (struct obj *) 0;
    m.has_offense = 0;
    if (mtmp->mpeaceful || is_animal(mtmp->data) || mindless(mtmp->data)
        || nohands(mtmp->data))
        return FALSE;
    if (u.uswallow)
        return FALSE;
    if (nh_hero_in_temple() && in_your_sanctuary(mtmp, 0, 0)) /* fo */
        return FALSE;
    if (dmgtype(mtmp->data, AD_HEAL)
        && !uwep && !uarmu && !uarm && !uarmh
        && !uarms && !uarmg && !uarmc && !uarmf)
        return FALSE;
    /* all offensive items require orthogonal or diagonal targetting */
    if (!Upolyd) { /* fo: off the lines lined_up() stores tbx/tby and fails without a draw */
        int dx = mtmp->mux - mtmp->mx, dy = mtmp->muy - mtmp->my, ax = abs(dx), ay = abs(dy);
        if (!((dx || dy) && (!dx || !dy || ax == ay) && (ax > ay ? ax : ay) < BOLT_LIM)) {
            tbx = dx;
            tby = dy;
            return FALSE;
        }
    }
    if (!lined_up(mtmp))
        return FALSE;'''),
])
patch('include/extern.h', [
    ('E boolean FDECL(find_offensive_far, (struct monst *));\n',
     'E boolean FDECL(find_offensive_far, (struct monst *));\nE boolean NDECL(nh_find_offensive_none);\n'),
])
p = s / 'src/monmove.c'; t = p.read_text()
a = t.index('\ndochug_fast(mtmp)\n'); b = t.index('\nm_digweapon_check(')
old = '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat)) || find_offensive(mtmp)))
                break;'''
assert t[a:b].count(old) == 1
t = t[:a] + t[a:b].replace(old, '''            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat))
                            || ((mtmp->mpeaceful || (nh_spw[mdat - mons] & (SPW_ANIMAL | SPW_MINDLESS | SPW_NOHANDS)))
                                ? nh_find_offensive_none() : find_offensive(mtmp)))) /* fo */
                break;''') + t[b:]
p.write_text(t)
print('fo applied')
