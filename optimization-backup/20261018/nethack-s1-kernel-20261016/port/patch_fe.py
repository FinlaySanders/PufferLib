"""fe: fleeing monsters take the fast path. The original turn reads mflee in four places: the teleport-away draw and the
regain-courage draw in dochug()'s prefix (replayed here in the original order, after wipe_engr_at() and before set_apparxy();
the confusion/stun draws between them belong to excluded states, the shriek/Medusa calls to excluded species), the move
condition and the approach sign, both already replayed by the fast path (it handles monsters that start fleeing mid-turn)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('NH_EW_ZERO(mflee); ', '')
rep('    if (m->mflee) return MT2WHY(5);\n', '    /* fe: mflee allowed */\n')
rep('''    if (head_engr) /* wipe_engr_at() is a no-op without an engraving on the level */
        wipe_engr_at(mtmp->mx, mtmp->my, 1, FALSE);
    set_apparxy(mtmp);''', '''    if (head_engr) /* wipe_engr_at() is a no-op without an engraving on the level */
        wipe_engr_at(mtmp->mx, mtmp->my, 1, FALSE);
    if (mtmp->mflee) { /* fe: the original's two fleeing draws, in order */
        if (!rn2(40) && SPWQ(mdat, SPW_TPORT, can_teleport(mdat)) && !mtmp->iswiz && !level.lflags.noteleport) {
            (void) rloc(mtmp, TRUE);
            return 0;
        }
        if (!mtmp->mfleetim && mtmp->mhp == mtmp->mhpmax && !rn2(25))
            mtmp->mflee = 0;
    }
    set_apparxy(mtmp);''')
p.write_text(t)
print('fe applied')
