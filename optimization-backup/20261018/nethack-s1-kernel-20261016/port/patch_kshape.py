"""kshape (census only, NH_MT2_CG): the joint shape of every fast monster turn. Each turn (one dochug_fast call) collects one bit
per shape-breaking event; the destructor prints the histogram, the per-event marginals and the share of turns inside candidate
kernel shapes. Turns are counted per call, so a turn interrupted by a prompt of another env can mix bits (rare)."""
import sys, re
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
NAMES = ['flee', 'inrange', 'muse', 'cast', 'hidestay', 'appr!=1', 'track', 'lineup', 'search', 'target', 'fallback', 'door',
         'nomove', 'dest_special', 'dest_obj', 'hider', 'near_tail', 'xt']
def rep(old, new, lo=None, hi=None, count=1):
    global t
    a = t.index(lo) if lo else 0; b = t.index(hi, a) if hi else len(t); seg = t[a:b]
    assert seg.count(old) == count, (seg.count(old), old[:70]); t = t[:a] + seg.replace(old, new) + t[b:]
names = ', '.join('"%s"' % n for n in NAMES)
rep('''#include "hack.h"
''', '''#include "hack.h"
#ifdef NH_MT2_CG
unsigned nh_ks; /* kshape: events of the current fast turn */
static unsigned long long nh_ks_hist[1 << %d];
#define KS(b) (nh_ks |= 1U << (b))
#define KS_RUN(e) ({ int ks_r_; nh_ks = 0; ks_r_ = (e); nh_ks_hist[nh_ks & ((1U << %d) - 1U)]++; ks_r_; })
__attribute__((destructor)) static void nh_ks_dump(void)
{
    static const char *nm[] = { %s };
    const int nb = %d;
    unsigned long long tot = 0, marg[32] = { 0 }, top[40]; unsigned topi[40]; int i, b, k, n = 0;
    unsigned shapes[] = { 0, 1U << 8, (1U << 8) | (1U << 9), (1U << 8) | (1U << 9) | (1U << 5) | (1U << 6) | (1U << 12) | (1U << 17),
                          (1U << 8) | (1U << 9) | (1U << 5) | (1U << 6) | (1U << 12) | (1U << 17) | (1U << 14) | (1U << 15) | (1U << 11) };
    for (i = 0; i < (1 << nb); i++) { tot += nh_ks_hist[i]; for (b = 0; b < nb; b++) if (i & (1 << b)) marg[b] += nh_ks_hist[i]; }
    if (!tot) return;
    fprintf(stderr, "KSHAPE turns %%llu\\n", tot);
    for (b = 0; b < nb; b++) fprintf(stderr, "KSHAPE marginal %%-12s %%6.2f%%%%\\n", nm[b], 100.0 * marg[b] / tot);
    for (k = 0; k < (int) (sizeof shapes / sizeof shapes[0]); k++) {
        unsigned long long in = 0;
        for (i = 0; i < (1 << nb); i++) if (!(i & ~shapes[k])) in += nh_ks_hist[i];
        fprintf(stderr, "KSHAPE shape%%d allowed %%05x inside %%6.2f%%%%\\n", k, shapes[k], 100.0 * in / tot);
    }
    for (k = 0; k < 40; k++) { unsigned long long best = 0; unsigned bi = 0; for (i = 0; i < (1 << nb); i++) if (nh_ks_hist[i] > best) { best = nh_ks_hist[i]; bi = i; }
        if (!best) break; top[k] = best; topi[k] = bi; nh_ks_hist[bi] = 0; n++; }
    for (k = 0; k < n; k++) {
        char buf[256]; int o = 0; buf[0] = 0;
        for (b = 0; b < nb; b++) if (topi[k] & (1U << b)) o += snprintf(buf + o, sizeof buf - o, "%%s%%s", o ? "+" : "", nm[b]);
        fprintf(stderr, "KSHAPE top %%2d %%6.2f%%%% %%s\\n", k + 1, 100.0 * top[k] / tot, o ? buf : "(none)");
    }
}
#else
#define KS(b) ((void) 0)
#define KS_RUN(e) (e)
#endif
''' % (len(NAMES), len(NAMES), names, len(NAMES)))
rep('''    if (nh_mt2_fast && mt2_eligible(mtmp))
        return dochug_fast(mtmp);''', '''    if (nh_mt2_fast && mt2_eligible(mtmp))
        return KS_RUN(dochug_fast(mtmp));''')
D0, D1 = '\ndochug_fast(mtmp)', '\nm_move(mtmp, after)'
rep('''    if (mtmp->mflee) { /* fe: the original's two fleeing draws, in order */''', '''    if (mtmp->mflee) { /* fe: the original's two fleeing draws, in order */
        KS(0);''', D0, D1)
rep('''    } else
        distfleeck(mtmp, &inrange, &nearby, &scared); /* not adjacent''', '''    } else
        KS(1), distfleeck(mtmp, &inrange, &nearby, &scared); /* not adjacent''', D0, D1)
rep('''    if (nh_d2mu <= 36) { /* dc */''', '''    if (nh_d2mu <= 36) { /* dc */
        KS(2);''', D0, D1)
rep('''            && !mtmp->mspec_used && (nh_spw[mdat - mons] & SPW_CASTER)) { /* mi */''', '''            && !mtmp->mspec_used && (nh_spw[mdat - mons] & SPW_CASTER)) { /* mi */
            KS(3);''', D0, D1)
rep('''                nh_mt2_hero_valid = 0; /* the near tail (attacks) may change hero properties */''', '''                nh_mt2_hero_valid = 0; /* the near tail (attacks) may change hero properties */
                KS(16);''', D0, D1)
M0, M1 = '\nm_move_fast(mtmp)', '\ndochug_fast(mtmp)'
rep('''    if ((spw & SPW_HIDESUNDER) && NH_SUMMARY(omx, omy).move_obj_present && rn2(10))
        return 0; /* do not leave hiding place */''', '''    if ((spw & SPW_HIDESUNDER) && NH_SUMMARY(omx, omy).move_obj_present && rn2(10)) {
        KS(4);
        return 0; /* do not leave hiding place */
    }''', M0, M1)
rep('''            register coord *cp = gettrack(omx, omy);
            if (cp) {''', '''            register coord *cp = gettrack(omx, omy);
            if (cp) {
                KS(6);''', M0, M1)
rep('''        if (Upolyd || nh_lined_geom(mtmp)) { /* v2.0:''', '''        if (Upolyd || nh_lined_geom(mtmp)) { KS(7); /* v2.0:''', M0, M1)
rep(''' look_for_obj:
            MT2C(C_SEARCH);''', ''' look_for_obj:
            MT2C(C_SEARCH); KS(8);''', M0, M1)
rep('''MT2C(C_TARGET);''', '''MT2C(C_TARGET); KS(9);''', M0, M1, count=2)
rep('''    /* can_tunnel: excluded */''', '''    /* can_tunnel: excluded */
    if (appr != 1) KS(5);''', M0, M1)
rep('''        if (cand & door_n) {''', '''        if (xt_excl) KS(17);
        if (cand & door_n) {
            KS(11);''', M0, M1)
rep('''        if ((cand & 0x145U) & ((0U - (unsigned int) origin_door) | door_n)) {''', '''        if ((cand & 0x145U) & ((0U - (unsigned int) origin_door) | door_n)) {
            KS(11);''', M0, M1)
rep('''        cnt = mfndpos(mtmp, poss, info, flag);''', '''        KS(10);
        cnt = mfndpos(mtmp, poss, info, flag);''', M0, M1)
rep('''    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);
''', '''    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);
    if (!mmoved) KS(12);
''', M0, M1)
rep('''            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) { /* mintrap()''', '''            if (IS_DOOR(TYP_AT(mtmp->mx, mtmp->my)) || TYP_AT(mtmp->mx, mtmp->my) == IRONBARS) KS(13);
            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) { /* mintrap()
                KS(13);''' if False else '''            if (IS_DOOR(TYP_AT(mtmp->mx, mtmp->my)) || TYP_AT(mtmp->mx, mtmp->my) == IRONBARS || NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) KS(13);
            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) { /* mintrap()''', M0, M1)
rep('''        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) {''', '''        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) {
            KS(14);''', M0, M1)
rep('''        if (SPWQ(ptr, SPW_HIDESUNDER, hides_under(ptr)) || ptr->mlet == S_EEL) {''', '''        if (SPWQ(ptr, SPW_HIDESUNDER, hides_under(ptr)) || ptr->mlet == S_EEL) {
            KS(15);''', M0, M1)
p.write_text(t)
print('kshape applied (%d events)' % len(NAMES))
