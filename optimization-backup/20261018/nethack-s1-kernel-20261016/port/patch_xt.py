"""xt: windows whose only bad cells hold a boulder, garlic or a trap stay on the window kernel. mfndpos() tests such a cell with
pure filters: garlic drops it for NOGARLIC movers, a boulder unless ALLOW_ROCK, a trap when it harms the mover and mtrapseen has its
type (m_move never passes ALLOW_TRAPS; the fast path is outside Sokoban, unconfused and seeing). Those cells leave the candidate
mask; the info bits the original would set there (NOGARLIC, ALLOW_ROCK, ALLOW_TRAPS) are read by nobody after the choice. A scare
monster scroll or an impossible trap type keeps the fallback."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('''static const unsigned int nh_k4_lane[5][4]''', '''/* xt: mfndpos_masked()'s trap test outside Sokoban */
static boolean
nh_trap_harms(struct monst *mon, int tt)
{
    struct permonst *mdat = mon->data;
    return (tt != RUST_TRAP || mdat == &mons[PM_IRON_GOLEM]) && tt != STATUE_TRAP && tt != VIBRATING_SQUARE
           && ((!is_pit(tt) && !is_hole(tt)) || (!is_flyer(mdat) && !is_floater(mdat) && !is_clinger(mdat)))
           && (tt != SLP_GAS_TRAP || !resists_sleep(mon))
           && (tt != BEAR_TRAP
               || (mdat->msize > MZ_SMALL && !amorphous(mdat) && !is_flyer(mdat) && !is_floater(mdat) && !is_whirly(mdat)
                   && !unsolid(mdat)))
           && (tt != FIRE_TRAP || !resists_fire(mon))
           && (tt != SQKY_BOARD || !is_flyer(mdat))
           && (tt != WEB || (!amorphous(mdat) && !webmaker(mdat) && !is_whirly(mdat) && !unsolid(mdat)))
           && (tt != ANTI_MAGIC || !resists_magm(mon));
}

/* xt: the window cells in c that mfndpos() drops for a boulder, garlic or a known trap; 0 when a cell keeps the fallback */
static int
nh_xt_excl(struct monst *mtmp, unsigned long long spw, int omx, int omy, unsigned int c, unsigned int *excl)
{
    unsigned int e = 0x10U; /* the origin bit, never a candidate: marks the window as decided here */
    int nogarlic = (spw & SPW_UNDEAD) && mtmp->data->mlet != S_GHOST;
    while (c) {
        int b = __builtin_ctz(c), nx = omx - 1 + b / 3, ny = omy - 1 + b % 3, tt;
        unsigned int pl = NH_SUMMARY(nx, ny).move_pile;
        c &= c - 1;
        if (pl & 4U)
            return 0;
        if (((pl & 2U) && nogarlic) || ((pl & 1U) && !(spw & SPW_THROWSROCKS)))
            e |= 1U << b;
        if (NH_SUMMARY(nx, ny).move_trap_present) {
            tt = NH_SUMMARY(nx, ny).move_trap;
            if (tt == 0 || tt >= TRAPNUM)
                return 0;
            if ((mtmp->mtrapseen & (1L << (tt - 1))) && nh_trap_harms(mtmp, tt))
                e |= 1U << b;
        }
    }
    *excl = e;
    return 1;
}

static const unsigned int nh_k4_lane[5][4]''')
rep('''    boolean unlock_known = 0; /* can_unlock is three inventory walks: computed only when a locked door is in reach */''',
    '''    boolean unlock_known = 0; /* can_unlock is three inventory walks: computed only when a locked door is in reach */
    unsigned int xt_excl = 0; /* xt */''')
rep('''        origin_door = ((cols[1].door & dmask) >> omy) & 1U;''', '''        if (bad) { /* xt */
            unsigned int pn = nh_move_neighbours(cols[0].pile, cols[1].pile, cols[2].pile, omy);
            unsigned int tn = nh_move_neighbours(cols[0].trap, cols[1].trap, cols[2].trap, omy);
            if (!(bad & ~(pn | tn)) && nh_xt_excl(mtmp, spw, omx, omy, pn | tn, &xt_excl))
                bad = 0;
        }
        origin_door = ((cols[1].door & dmask) >> omy) & 1U;''')
rep('''        unsigned int cand = nonrock_n & ~occ;''', '''        unsigned int cand = nonrock_n & ~occ & ~xt_excl; /* xt */''')
rep('''#ifndef NH_MT2_TRACE
        { /* k4 */''', '''#ifdef NH_MT2_CG
        if (xt_excl) {
            coord rp[9];
            long ri[9], rf = mtmp->mpeaceful ? (ALLOW_SANCT | ALLOW_SSM) : ALLOW_U;
            unsigned int rm = 0;
            int rn, k;
            xchar sx = mtmp->mux, sy = mtmp->muy;
            if (spw & SPW_MINION) rf |= ALLOW_SANCT;
            if (spw & SPW_PASSBARS) rf |= ALLOW_BARS;
            if ((spw & SPW_HUMAN) || ptr == &mons[PM_MINOTAUR]) rf |= ALLOW_SSM;
            if ((spw & SPW_UNDEAD) && ptr->mlet != S_GHOST) rf |= NOGARLIC;
            if (spw & SPW_THROWSROCKS) rf |= ALLOW_ROCK;
            if (can_open) rf |= OPENDOOR;
            if (can_open && monhaskey(mtmp, TRUE)) rf |= UNLOCKDOOR;
            if (doorbuster) rf |= BUSTDOOR;
            rn = mfndpos(mtmp, rp, ri, rf);
            mtmp->mux = sx, mtmp->muy = sy;
            for (k = 0; k < rn; k++) rm |= 1U << (3 * (rp[k].x - omx + 1) + (rp[k].y - omy + 1));
            if (rm != cand) fprintf(stderr, "XT_ORACLE cand %x vs mfndpos %x at %d,%d\\n", cand, rm, omx, omy);
        }
#endif
#ifndef NH_MT2_TRACE
        { /* k4 */''')
p.write_text(t)
print('xt applied')
