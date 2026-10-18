"""census (CG builds only): slow-path reasons split by status field and by species, printed by nh_mt2_dump (NH_MT2_STATS)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:60]); p.write_text(t.replace(old, new))
import re
_mm = (s / 'src/monmove.c').read_text()
_hd = '/* hd: mundetected allowed */' in _mm
_st = ('''    if (m->mconf || m->mstun || m->mtrapped || m->meating || !m->mcanmove || !m->mcansee
        || M_AP_TYPE(m) != M_AP_NOTHING || m->cham != NON_PM || m == u.ustuck) /* hd: mundetected allowed */
        return MT2WHY(6);''' if _hd else '''    if (m->mconf || m->mstun || m->mtrapped || m->meating || !m->mcanmove || !m->mcansee
        || m->mundetected || M_AP_TYPE(m) != M_AP_NOTHING || m->cham != NON_PM || m == u.ustuck)
        return MT2WHY(6);''')
edit('src/monmove.c', _st, _st.replace('        return MT2WHY(6);', '').rstrip() + ''' {
#ifdef NH_MT2_CG
        extern unsigned long long nh_mt2_why_st[12];
        nh_mt2_why_st[m->mconf ? 0 : m->mstun ? 1 : m->mtrapped ? 2 : m->meating ? 3 : !m->mcanmove ? 4 : !m->mcansee ? 5
                      : m->mundetected ? 6 : M_AP_TYPE(m) != M_AP_NOTHING ? 7 : m->cham != NON_PM ? 8 : 9]++;
#endif
        return MT2WHY(6);
    }''')
edit('src/monmove.c', 'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12];',
     'unsigned long long nh_mt2_why[16], nh_mt2_why_sp[NUMMONS], nh_mt2_why_h[12], nh_mt2_why_st[12];')
edit('src/nle.c', '''      int w; for (w = 0; w < 11; w++) fprintf(f, "why_%s %llu\\n", why[w], nh_mt2_why[w]); }''',
     '''      int w; for (w = 0; w < 11; w++) fprintf(f, "why_%s %llu\\n", why[w], nh_mt2_why[w]); }
    { extern unsigned long long nh_mt2_why_st[12], nh_mt2_why_sp[NUMMONS]; static const char *st[] = {"conf","stun","trapped","eating","cantmove","blind","undetected","mimic","cham","stuck"};
      int w; for (w = 0; w < 10; w++) fprintf(f, "status_%s %llu\\n", st[w], nh_mt2_why_st[w]);
      for (w = 0; w < NUMMONS; w++) if (nh_mt2_why_sp[w]) fprintf(f, "species %s %llu\\n", mons[w].mname, nh_mt2_why_sp[w]); }''')
print('census applied')
