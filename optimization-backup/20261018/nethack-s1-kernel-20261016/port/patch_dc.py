"""dc: the fast turn computes each hero distance once. dochug_fast(): dist2(monster, believed hero) twice before the move (the
out-of-range lane and the item-use range) with only distfleeck() between, which moves nobody. m_move_fast(): distmin(monster,
believed hero) in the object search and in the window; mux/muy are set by its own set_apparxy() and written nowhere after."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('''    if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) > (BOLT_LIM * BOLT_LIM)) { /* fl: out of range''',
    '''    int nh_d2mu = dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy); /* dc */
    if (nh_d2mu > (BOLT_LIM * BOLT_LIM)) { /* fl: out of range''')
rep('''    if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) <= 36) {
        if (find_defensive(mtmp)) {
            if (use_defensive(mtmp) != 0)
                return 1;
        } else if (find_misc(mtmp)) {
            if (use_misc(mtmp) != 0)
                return 1;
        }
    } else
        nh_muse_far_misc();''', '''    if (nh_d2mu <= 36) { /* dc */
        if (find_defensive(mtmp)) {
            if (use_defensive(mtmp) != 0)
                return 1;
        } else if (find_misc(mtmp)) {
            if (use_misc(mtmp) != 0)
                return 1;
        }
    } else
        nh_muse_far_misc();''')
rep('''    set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */''',
    '''    set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */
    int nh_dmu = distmin(omx, omy, mtmp->mux, mtmp->muy); /* dc */''')
rep('''        if (distmin(mtmp->mux, mtmp->muy, omx, omy) < SQSRCHRADIUS
            && !mtmp->mpeaceful)
            minr--;
        /* guards shouldn't get too distracted */
        if (!mtmp->mpeaceful && SPWQ(ptr, SPW_MERC, is_mercenary(ptr)))
            minr = 1;

        if ((likegold || likegems || likeobjs || likemagic || likerock
             || conceals) && (!mt2_in_shop(omx, omy)''', '''        if (nh_dmu < SQSRCHRADIUS /* dc */
            && !mtmp->mpeaceful)
            minr--;
        /* guards shouldn't get too distracted */
        if (!mtmp->mpeaceful && SPWQ(ptr, SPW_MERC, is_mercenary(ptr)))
            minr = 1;

        if ((likegold || likegems || likeobjs || likemagic || likerock
             || conceals) && (!mt2_in_shop(omx, omy)''')
rep('''                && distmin(omx, omy, mtmp->mux, mtmp->muy) > 1; /* k4: distmin to the hero > 1 since eligibility */''',
    '''                && nh_dmu > 1; /* k4: distmin to the hero > 1 since eligibility; dc */''')
p.write_text(t)
print('dc applied')
