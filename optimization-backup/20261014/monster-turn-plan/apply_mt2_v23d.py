"""v2.3d = branch program small batch (B3): (1) mt2_status_ok ORs every masked-word mismatch over its fixed word count instead of
returning at the first (pure; same result); mt2_eligible_fast evaluates its terms without short-circuit and returns their AND (all
pure; mt2_hero_bad() may now be computed at a call whose status test fails, which reads the same hero state the next use would read:
every writer of those properties is followed by an invalidation before the next use; CG builds keep MT2_ELIG_MISMATCH).
(2) nh_newsym_moved_far: the visibility test and the remembered-lit-floor test are combined with bitwise operators into one
well-predicted branch each (pure reads, same outcome)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:100]); (src / p).write_text(t.replace(old, new))
rep('src/monmove.c', '''    for (i = 0; i < nh_mt2_ew.n; i++) {
        unsigned long long w;
        memcpy(&w, b + nh_mt2_ew.off[i], 8);
        if ((w & nh_mt2_ew.mask[i]) != nh_mt2_ew.want[i]) return 0;
    }
    return 1;
}''', '''    {
        unsigned long long bad = 0; /* v2.3d: every word, no early exit */
        for (i = 0; i < nh_mt2_ew.n; i++) {
            unsigned long long w;
            memcpy(&w, b + nh_mt2_ew.off[i], 8);
            bad |= (w & nh_mt2_ew.mask[i]) ^ nh_mt2_ew.want[i];
        }
        return bad == 0;
    }
}''')
rep('src/monmove.c', '''    if (!mt2_status_ok(m) || m == u.ustuck) return 0;
    if (nh_spw[m->data - mons] & SPW_MT2_NOFAST) return 0;
    if (mt2_hero_bad()) return 0;
    {
        int ddx = abs(m->mx - u.ux), ddy = abs(m->my - u.uy);
        if ((ddx > ddy ? ddx : ddy) <= 1) return 0;
    }
    return 1;''', '''    int ddx = abs(m->mx - u.ux), ddy = abs(m->my - u.uy); /* v2.3d: all terms pure, combined without short-circuit */
    return mt2_status_ok(m) & (m != u.ustuck) & !(nh_spw[m->data - mons] & SPW_MT2_NOFAST) & !mt2_hero_bad()
           & ((ddx > ddy ? ddx : ddy) > 1);''')
rep('src/display.c', '''    if (!(s & NH_SENSE_VALID) || (s & NH_SENSE_SPECIAL) || cansee(x, y))
        goto full;
    if ((s & ~NH_SENSE_VALID) && (mon = m_at(x, y)) != 0) {''', '''    if (!(s & NH_SENSE_VALID) | !!(s & NH_SENSE_SPECIAL) | !!cansee(x, y)) /* v2.3d: one branch */
        goto full;
    if ((s & ~NH_SENSE_VALID) && (mon = m_at(x, y)) != 0) {''')
rep('src/display.c', '''    lev = &(NH_TILE(x, y));
    if ((!lev->waslit || (flags.dark_room && iflags.use_color))
        && ((lev->glyph == cmap_to_glyph(S_litcorr) && lev->typ == CORR)
            || (lev->glyph == cmap_to_glyph(S_room) && lev->typ == ROOM)))
        goto full;
    gb = (gbuf_state *) nh_cur->nh_lazy[15];
    if (!gb || gb->glyph[y][x] != lev->glyph)
        goto full;
    return;''', '''    lev = &(NH_TILE(x, y));
    gb = (gbuf_state *) nh_cur->nh_lazy[15];
    if (!gb)
        goto full;
    { /* v2.3d: remembered-lit-floor test and glyph compare as one branch */
        int g = lev->glyph, ty = lev->typ;
        int drk = !lev->waslit | (!!flags.dark_room & !!iflags.use_color);
        int flr = ((g == cmap_to_glyph(S_litcorr)) & (ty == CORR)) | ((g == cmap_to_glyph(S_room)) & (ty == ROOM));
        if ((drk & flr) | (gb->glyph[y][x] != g))
            goto full;
    }
    return;''')
print('v2.3d applied')

# (3) fill_obs inventory state and true glyphs: the same bytes from bitwise combinations of 0/1 flags (pure reads; objects[] and
# object_defaults[] are read for every item instead of only when the short-circuit reaches them)
w = src / 'win/rl/winrl.cc'; t = w.read_text()
old = '''            st[0] = (otmp->bknown && otmp->oclass != COIN_CLASS)
                        ? (otmp->cursed ? 1 : (otmp->blessed ? 3 : 2))
                        : 0;
            boolean shows_spe =
                otmp->oclass == WEAPON_CLASS || otmp->oclass == ARMOR_CLASS
                || otmp->oclass == RING_CLASS || otmp->oclass == WAND_CLASS
                || is_weptool(otmp) || object_defaults[otmp->otyp].oc_charged;
            st[1] =
                (otmp->known && shows_spe) ? otmp->spe : (signed char) -128;
            if (otmp->oclass == RING_CLASS && !(otmp->dknown && objects[otmp->otyp].oc_name_known)) st[1] = 0;
            st[2] = otmp->quan > 127 ? 127 : (signed char) otmp->quan;'''
assert t.count(old) == 1
new = '''            /* v2.3d: branch-free forms of the same fields (0/1 flags combined bitwise) */
            int oc = otmp->oclass;
            int nk = (int) otmp->dknown & (int) objects[otmp->otyp].oc_name_known;
            int weptool = (oc == TOOL_CLASS) & (object_defaults[otmp->otyp].oc_skill != P_NONE);
            int buc = 2 + (int) otmp->blessed - (int) otmp->cursed * (1 + (int) otmp->blessed); /* cursed 1, blessed 3, else 2 */
            st[0] = (signed char) (buc & -((int) otmp->bknown & (oc != COIN_CLASS)));
            int shows_spe = (oc == WEAPON_CLASS) | (oc == ARMOR_CLASS) | (oc == RING_CLASS) | (oc == WAND_CLASS) | weptool
                            | (object_defaults[otmp->otyp].oc_charged != 0);
            int spm = -((int) otmp->known & shows_spe);
            int s1 = ((int) otmp->spe & spm) | (-128 & ~spm);
            s1 &= -(int) !((oc == RING_CLASS) & !nk);
            st[1] = (signed char) s1;
            st[2] = otmp->quan > 127 ? 127 : (signed char) otmp->quan;'''
t = t.replace(old, new)
old = '''            boolean erodible =
                otmp->oclass == WEAPON_CLASS || otmp->oclass == ARMOR_CLASS
                || is_weptool(otmp) || otmp->oclass == BALL_CLASS
                || otmp->oclass == CHAIN_CLASS;
            st[3] = erodible ? (signed char) otmp->oeroded : 0;
            st[4] = erodible ? (signed char) otmp->oeroded2 : 0;
            st[5] = (signed char) (((otmp->owornmask
                                     & (W_ARMOR | W_ACCESSORY | W_SADDLE))
                                        ? 1
                                        : 0)
                                   | ((otmp->owornmask & W_WEP) ? 2 : 0)
                                   | ((otmp->owornmask & W_SWAPWEP) ? 4 : 0)
                                   | ((otmp->owornmask & W_QUIVER) ? 8 : 0)
                                   | ((otmp->opoisoned && !Is_container(otmp)) ? 16 : 0)
                                   | (otmp->greased ? 32 : 0)
                                   | ((erodible && otmp->rknown
                                       && otmp->oerodeproof)
                                          ? 64
                                          : 0));
            st[6] =
                (otmp->dknown && objects[otmp->otyp].oc_name_known) ? 1 : 0;'''
assert t.count(old) == 1
new = '''            int erodible = (oc == WEAPON_CLASS) | (oc == ARMOR_CLASS) | weptool | (oc == BALL_CLASS) | (oc == CHAIN_CLASS);
            st[3] = (signed char) ((int) otmp->oeroded & -erodible);
            st[4] = (signed char) ((int) otmp->oeroded2 & -erodible);
            {
                long wm = otmp->owornmask;
                st[5] = (signed char) ((int) ((wm & (W_ARMOR | W_ACCESSORY | W_SADDLE)) != 0)
                                       | ((int) ((wm & W_WEP) != 0) << 1)
                                       | ((int) ((wm & W_SWAPWEP) != 0) << 2)
                                       | ((int) ((wm & W_QUIVER) != 0) << 3)
                                       | (((int) otmp->opoisoned & !Is_container(otmp)) << 4)
                                       | ((int) otmp->greased << 5)
                                       | ((erodible & (int) otmp->rknown & (int) otmp->oerodeproof) << 6));
            }
            st[6] = (signed char) nk;'''
t = t.replace(old, new)
old = '''            obs->inv_true_glyphs[i] =
                (otmp->dknown && objects[otmp->otyp].oc_name_known)
                    ? GLYPH_OBJ_OFF + otmp->otyp
                    : NO_GLYPH;'''
assert t.count(old) == 1
t = t.replace(old, '''            int tm = -((int) otmp->dknown & (int) objects[otmp->otyp].oc_name_known); /* v2.3d: select without a branch */
            obs->inv_true_glyphs[i] = ((GLYPH_OBJ_OFF + otmp->otyp) & tm) | (NO_GLYPH & ~tm);''')
w.write_text(t)
print('v2.3d fill_obs part applied')

# (4) window: NODIAG species lose their diagonal candidates by a mask (the diagonal-door and squeeze blocks below then see none,
# exactly as the original skipped them), and the diagonal-door test is one bitwise condition equal to the original && / || chain
m = src / 'src/monmove.c'; t = m.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
old = '''        if (spw & SPW_NODIAG) {
            cand &= 0x0aaU;
        } else if ((cand & 0x145U) && (origin_door || (cand & door_n & 0x145U))) {'''
assert fm.count(old) == 1
fm = fm.replace(old, '''        cand &= (spw & SPW_NODIAG) ? 0x0aaU : 0x1ffU; /* v2.3d: NODIAG = no diagonal candidates; the blocks below then see none */
        if ((cand & 0x145U) & ((0U - (unsigned int) origin_door) | door_n)) { /* v2.3d: one test, same as (diag && (origin door || diag door)) */''')
old = '''        if (spw & SPW_NODIAG) {
            ;
        } else if (cand & 0x145U) {'''
assert fm.count(old) == 1
fm = fm.replace(old, '''        if (cand & 0x145U) { /* v2.3d: NODIAG species have no diagonal candidates here */''')
t = t[:a] + fm + t[b:]
m.write_text(t)
print('v2.3d window part applied')
