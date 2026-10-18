"""census3 (CG builds only): why a fast move's window is not plain (falls back to mfndpos): bad cells by kind, origin special or
gas, temple level, Sokoban, believed hero adjacent."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:60]); p.write_text(t.replace(old, new))
edit('src/monmove.c', '''#ifdef NH_MT2_CG
        if (distmin(omx, omy, u.ux, u.uy) <= 1) fprintf(stderr, "K4_ORACLE hero adjacent at %d,%d\\n", omx, omy);
#endif''', '''#ifdef NH_MT2_CG
        if (distmin(omx, omy, u.ux, u.uy) <= 1) fprintf(stderr, "K4_ORACLE hero adjacent at %d,%d\\n", omx, omy);
        {
            extern unsigned long long nh_cen_plain[16];
            unsigned int sp = nh_move_neighbours((cols[0].special & ~cols[0].door), (cols[1].special & ~cols[1].door), (cols[2].special & ~cols[2].door), omy),
                         pl = nh_move_neighbours(cols[0].pile, cols[1].pile, cols[2].pile, omy), tr = nh_move_neighbours(cols[0].trap, cols[1].trap, cols[2].trap, omy),
                         gs = nh_move_neighbours(cols[0].gas, cols[1].gas, cols[2].gas, omy);
            nh_cen_plain[0]++;
            if (plain) nh_cen_plain[1]++;
            else {
                nh_cen_plain[2] += sp != 0; nh_cen_plain[3] += pl != 0; nh_cen_plain[4] += tr != 0; nh_cen_plain[5] += gs != 0;
                nh_cen_plain[6] += (((((cols[1].special & ~(cols[1].door & dmask)) | cols[1].gas) >> omy) & 1U) != 0);
                nh_cen_plain[7] += level.lflags.has_temple != 0; nh_cen_plain[8] += Sokoban != 0;
                nh_cen_plain[9] += distmin(omx, omy, mtmp->mux, mtmp->muy) <= 1;
                nh_cen_plain[10] += (tr != 0) && !sp && !pl && !gs; /* traps alone */
                nh_cen_plain[11] += (pl != 0) && !sp && !tr && !gs; /* piles alone */
                nh_cen_plain[12] += (sp != 0) && !pl && !tr && !gs; /* special terrain alone */
            }
        }
#endif''')
edit('src/monmove.c', 'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12], nh_mt2_why_st[12], nh_cen_dig[16];',
     'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12], nh_mt2_why_st[12], nh_cen_dig[16], nh_cen_plain[16];')
edit('src/nle.c', '''      for (w = 8; w < 12; w++) if (nh_cen_dig[w]) fprintf(f, "hidden objat=%d hides_under=%d %llu\\n", w & 1, (w >> 1) & 1, nh_cen_dig[w]); }''',
     '''      for (w = 8; w < 12; w++) if (nh_cen_dig[w]) fprintf(f, "hidden objat=%d hides_under=%d %llu\\n", w & 1, (w >> 1) & 1, nh_cen_dig[w]); }
    { extern unsigned long long nh_cen_plain[16]; static const char *nm[] = {"windows","plain","bad_special","bad_pile","bad_trap","bad_gas","origin_special_gas","temple","sokoban","hero_adjacent","trap_only","pile_only","special_only"};
      int w; for (w = 0; w < 13; w++) fprintf(f, "window %s %llu\\n", nm[w], nh_cen_plain[w]); }''')
print('census3 applied')
