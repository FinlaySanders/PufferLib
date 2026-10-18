"""census2 (CG builds only): slow-path monster moves by digging capability as mfndpos() sees it (rockok/treeok), and hider moves."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:60]); p.write_text(t.replace(old, new))
edit('src/monmove.c', '''    if (!Is_rogue_level(&u.uz))
        can_tunnel = SPWQ(ptr, SPW_TUNNELS, tunnels(ptr));
    can_open = !(SPWQ(ptr, SPW_NOHANDS, nohands(ptr)) || SPWQ(ptr, SPW_VERYSMALL, verysmall(ptr)));''', '''    if (!Is_rogue_level(&u.uz))
        can_tunnel = SPWQ(ptr, SPW_TUNNELS, tunnels(ptr));
#ifdef NH_MT2_CG
    {
        extern unsigned long long nh_cen_dig[16];
        if (can_tunnel) {
            int rk, tk; struct obj *mw = MON_WEP(mtmp);
            if (!needspick(ptr)) rk = tk = 1;
            else if (mw && mw->cursed && mtmp->weapon_check == NO_WEAPON_WANTED) { rk = is_pick(mw); tk = is_axe(mw); }
            else { rk = m_carrying(mtmp, PICK_AXE) || (m_carrying(mtmp, DWARVISH_MATTOCK) && !which_armor(mtmp, W_ARMS));
                   tk = m_carrying(mtmp, AXE) || (m_carrying(mtmp, BATTLE_AXE) && !which_armor(mtmp, W_ARMS)); }
            nh_cen_dig[(rk ? 1 : 0) | (tk ? 2 : 0) | (needspick(ptr) ? 4 : 0)]++;
        }
        if (mtmp->mundetected) nh_cen_dig[8 + (OBJ_AT(mtmp->mx, mtmp->my) ? 1 : 0) + (hides_under(ptr) ? 2 : 0)]++;
    }
#endif
    can_open = !(SPWQ(ptr, SPW_NOHANDS, nohands(ptr)) || SPWQ(ptr, SPW_VERYSMALL, verysmall(ptr)));''')
edit('src/monmove.c', 'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12], nh_mt2_why_st[12];',
     'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12], nh_mt2_why_st[12], nh_cen_dig[16];')
edit('src/nle.c', '''      for (w = 0; w < NUMMONS; w++) if (nh_mt2_why_sp[w]) fprintf(f, "species %s %llu\\n", mons[w].mname, nh_mt2_why_sp[w]); }''',
     '''      for (w = 0; w < NUMMONS; w++) if (nh_mt2_why_sp[w]) fprintf(f, "species %s %llu\\n", mons[w].mname, nh_mt2_why_sp[w]); }
    { extern unsigned long long nh_cen_dig[16]; int w;
      for (w = 0; w < 8; w++) if (nh_cen_dig[w]) fprintf(f, "dig needspick=%d rockok=%d treeok=%d %llu\\n", (w >> 2) & 1, w & 1, (w >> 1) & 1, nh_cen_dig[w]);
      for (w = 8; w < 12; w++) if (nh_cen_dig[w]) fprintf(f, "hidden objat=%d hides_under=%d %llu\\n", w & 1, (w >> 1) & 1, nh_cen_dig[w]); }''')
print('census2 applied')
