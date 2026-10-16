"""sc: the object search's per-candidate callees. (1) touch_artifact() of a non-artifact only clears touch_blasted and returns 1:
done inline. (2) onscary() inline for the search, with the pile summary bit (move_pile & 4, kept by nh_pile_update: a scroll of
scare monster in the pile) in place of the sobj_at() walk, as mfndpos's nh_mover_scary does. (3) can_carry() compares against the
per-species max_mon_load() table (nh_spw_maxload, already m_move_fast's). All pure rewrites."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n')
fm = t[a:b]
def rep(old, new, n):
    global fm
    assert fm.count(old) == n, (fm.count(old), old[:90]); fm = fm.replace(old, new)
rep('''                        && touch_artifact(otmp, mtmp)) {''',
    '''                        && (otmp->oartifact ? touch_artifact(otmp, mtmp) : (nh_cur->g_artifact_c_touch_blasted = FALSE, 1))) { /* sc */''', 2)
rep('''                            && !onscary(xx, yy, mtmp)) {''', '''                            && !mt2_onscary(xx, yy, mtmp)) { /* sc */''', 2)
helper = '''
/* sc: onscary() with the pile summary bit in place of sobj_at(SCR_SCARE_MONSTER) */
#ifdef NH_MT2_CG
static inline boolean mt2_onscary_(int, int, struct monst *);
#endif
static inline boolean
mt2_onscary(int x, int y, struct monst *mtmp)
{
#ifdef NH_MT2_CG
    boolean r = mt2_onscary_(x, y, mtmp);
    if (r != onscary(x, y, mtmp)) fprintf(stderr, "ONSCARY_ORACLE %d,%d\\n", x, y);
    return r;
}
static inline boolean
mt2_onscary_(int x, int y, struct monst *mtmp)
{
#endif
    if (mtmp->iswiz || is_lminion(mtmp) || mtmp->data == &mons[PM_ANGEL]
        || is_rider(mtmp->data)
        || (mtmp->isshk && inhishop(mtmp))
        || (mtmp->ispriest && inhistemple(mtmp)))
        return FALSE;
    if (x == 0 && y == 0)
        return TRUE;
    if (IS_ALTAR(TYP_AT(x, y))
        && (mtmp->data->mlet == S_VAMPIRE || is_vampshifter(mtmp)))
        return TRUE;
    if (NH_SUMMARY(x, y).move_pile & 4U)
        return TRUE;
    return (((u.ux == x && u.uy == y)
             || (Displaced && mtmp->mux == x && mtmp->muy == y))
            && !(mtmp->isshk || mtmp->isgd || !mtmp->mcansee
                 || mtmp->mpeaceful || mtmp->data->mlet == S_HUMAN
                 || mtmp->data == &mons[PM_MINOTAUR]
                 || Inhell || In_endgame(&u.uz))
            && sengr_at("Elbereth", x, y, TRUE));
}
'''
t = t[:a] + fm + t[b:]
k = t.index('\nstatic int\nm_move_fast(mtmp)\n')
t = t[:k] + helper + t[k:]
p.write_text(t)
p = s / 'src/mon.c'; t = p.read_text()
old = '''    if (curr_mon_load(mtmp) + newload > max_mon_load(mtmp))
        return 0;

    return iquan;'''
assert t.count(old) == 1
t = t.replace(old, '''    if (curr_mon_load(mtmp) + newload > nh_spw_maxload[mdat - mons]) /* sc: max_mon_load() per species */
        return 0;

    return iquan;''')
p.write_text(t)
print('sc applied')
