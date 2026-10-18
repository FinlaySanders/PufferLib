"""dw: dwarves (tunnellers that need a pick) without a usable pick or axe take the fast path. For them mfndpos()'s rockok and
treeok are both FALSE, so ALLOW_DIG adds no candidate and thrudoor stays FALSE: the window is the ordinary one. What remains of
the tunnelling code is replayed in the original order: can_tunnel (Rogue level, the hostile-and-close rule), m_digweapon_check()
after the choice, the door code skipped for tunnellers, and mdig_tunnel() after the move (its rnd(12) draw on every move, door
breaking). Dwarves carrying a pick, mattock or axe stay on the original path (nh_mt2_can_dig)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, pairs):
    p = s / rel; t = p.read_text()
    for old, new in pairs:
        assert t.count(old) == 1, (rel, t.count(old), old[:90]); t = t.replace(old, new)
    p.write_text(t)
edit('src/mondata.c', [('if (is_covetous(p) || tunnels(p) || passes_walls(p)', 'if (is_covetous(p) || (tunnels(p) && !needspick(p)) || passes_walls(p)')])
edit('src/monmove.c', [
    ('''static int
mt2_eligible_fast(struct monst *m)
{''', '''/* dw: mfndpos()'s rockok || treeok for a tunneller (pure: weapon and inventory reads) */
static int
nh_mt2_can_dig(struct monst *m)
{
    struct obj *mw = MON_WEP(m);
    if (!needspick(m->data))
        return 1;
    if (mw && mw->cursed && m->weapon_check == NO_WEAPON_WANTED)
        return is_pick(mw) || is_axe(mw);
    return m_carrying(m, PICK_AXE) || (m_carrying(m, DWARVISH_MATTOCK) && !which_armor(m, W_ARMS))
           || m_carrying(m, AXE) || (m_carrying(m, BATTLE_AXE) && !which_armor(m, W_ARMS));
}
static int
mt2_eligible_fast(struct monst *m)
{'''),
    ('''           & ((ddx > ddy ? ddx : ddy) > 1);
}''', '''           & ((ddx > ddy ? ddx : ddy) > 1) & !((nh_spw[m->mnum] & SPW_TUNNELS) && nh_mt2_can_dig(m)); /* dw */
}'''),
    ('''    if (nh_spw[p - mons] & SPW_MT2_NOFAST) {
        MT2WHY_SP(p - mons);
        return MT2WHY(7);
    }''', '''    if (nh_spw[p - mons] & SPW_MT2_NOFAST) {
        MT2WHY_SP(p - mons);
        return MT2WHY(7);
    }
    if ((nh_spw[p - mons] & SPW_TUNNELS) && nh_mt2_can_dig(m)) /* dw */
        return MT2WHY(7);'''),
    ('''    doorbuster = (spw & SPW_GIANT) != 0;
    /* can_unlock (three inventory walks) is only read with a door in reach: computed on the fallback path */''',
     '''    doorbuster = (spw & SPW_GIANT) != 0;
    if ((spw & SPW_TUNNELS) && !Is_rogue_level(&u.uz)) /* dw */
        can_tunnel = 1;
    /* can_unlock (three inventory walks) is only read with a door in reach: computed on the fallback path */'''),
    ('''    /* can_tunnel: excluded */
''', '''    /* dw: don't tunnel if hostile and close enough to prefer a weapon */
    if (can_tunnel && (spw & SPW_NEEDSPICK) && (!mtmp->mpeaceful || Conflict) && dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) <= 8)
        can_tunnel = 0;
#ifdef NH_MT2_CG
    if ((spw & SPW_TUNNELS) && nh_mt2_can_dig(mtmp))
        fprintf(stderr, "DW_ORACLE digging mover on the fast path id%u\\n", mtmp->m_id);
#endif
'''),
    ('''        if (doorbuster)
            flag |= BUSTDOOR;
        cnt = mfndpos(mtmp, poss, info, flag);''', '''        if (doorbuster)
            flag |= BUSTDOOR;
        if (can_tunnel)
            flag |= ALLOW_DIG; /* dw */
        cnt = mfndpos(mtmp, poss, info, flag);'''),
    ('''        /* itsstuck(): not u.ustuck; m_digweapon_check(): no tunneller */
''', '''        /* itsstuck(): not u.ustuck */
        if (mmoved == 1 && (spw & SPW_TUNNELS) && m_digweapon_check(mtmp, nix, niy)) /* dw */
            return 3;
'''),
    ('''            /* can_tunnel and u.uswallow: excluded */
''', '''            if (can_tunnel && mdig_tunnel(mtmp)) /* dw: possibly dig; u.uswallow: excluded */
                return 2; /* mon died (position already updated) */
''')])
print('dw applied')
