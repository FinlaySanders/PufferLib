"""k1 (kernel round 1, dispatch + entry): (1) set_apparxy() for a fast-path monster without Invis or Displaced always takes
found_you (tame, ustuck, !mcansee and Underwater are excluded by eligibility): both calls become the two stores; with Invis or
Displaced the original call stays. (2) the undirected-spell test reads the caster bit first: all three terms are pure."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('''    set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */''',
    '''    if (Invis || Displaced) /* k1: otherwise set_apparxy() takes found_you */
        set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */
    else
        mtmp->mux = u.ux, mtmp->muy = u.uy;''')
rep('''    set_apparxy(mtmp); /* believed hero position (original function: exact for Invis/Displaced) */''',
    '''    if (Invis || Displaced) /* k1 */
        set_apparxy(mtmp); /* believed hero position (original function: exact for Invis/Displaced) */
    else
        mtmp->mux = u.ux, mtmp->muy = u.uy;''')
rep('''        if (dist2(mtmp->mx, mtmp->my, u.ux, u.uy) <= 49
            && !mtmp->mspec_used && (nh_spw[mdat - mons] & SPW_CASTER)) { /* mi */''',
    '''        if ((nh_spw[mdat - mons] & SPW_CASTER) && !mtmp->mspec_used /* k1: the rare caster bit first */
            && dist2(mtmp->mx, mtmp->my, u.ux, u.uy) <= 49) { /* mi */''')
p.write_text(t)
print('k1 applied')
