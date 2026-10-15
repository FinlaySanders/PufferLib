"""Fast-move census (NH_MT2_CG builds only; plain/PGO builds compile none of it): frequency of every phase and branch of
dochug_fast/m_move_fast per eligible move, RNG draws per eligible move, plus far-display fallbacks."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-headroom-20261015/engines/fmc/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:80]); (src / p).write_text(t.replace(old, new))

NAMES = ['call', 'hide_stay', 'conf', 'appr1', 'appr0', 'apprm1', 'shouldsee', 'gettrack', 'gettrack_hit', 'lined_call', 'in_line',
         'likes', 'search', 'box_objs', 'box_cursor', 'target', 'target_here', 'plain', 'fallback', 'door_cand', 'diag_door', 'squeeze',
         'worm', 'cnt0', 'cnt1', 'cnt2', 'cnt3', 'cnt4', 'cnt5', 'cnt6', 'cnt7', 'cnt8', 'trackmask', 'trackskip', 'moved', 'stay',
         'allow_u', 'attackm', 'post_trap', 'post_obj', 'post_hide', 'sel_appr1', 'sel_appr0', 'sel_apprm1',
         'dc_call', 'dc_engr', 'dc_near36', 'dc_defensive', 'dc_misc', 'dc_wield', 'dc_cast', 'dc_mmove_ret2', 'dc_case1', 'dc_case1_ranged',
         'dc_find_offensive', 'dc_recalc_far', 'draws', 'd0', 'd1', 'd2', 'd3', 'd4_5', 'd6_9', 'd10p']
IDX = {n: i for i, n in enumerate(NAMES)}
assert len(NAMES) <= 64

# counters + RNG draw tally (CG only)
rep('src/monmove.c', '#define MT2C(k) do { if (nh_mt2_cur_elig) nh_mt2_c[k]++; } while (0)\n',
    '#define MT2C(k) do { if (nh_mt2_cur_elig) nh_mt2_c[k]++; } while (0)\n'
    'unsigned long long nh_fm_c[64];\n#define FMC(k) do { if (nh_mt2_cur_elig) nh_fm_c[k]++; } while (0)\n'
    + ''.join(f'#define F_{n.upper()} {i}\n' for n, i in IDX.items()))
rep('src/rnd.c', 'static int\nRND(int x)\n{\n', '#ifdef NH_MT2_CG\n__thread unsigned long long nh_rnd_draws;\n#endif\nstatic int\nRND(int x)\n{\n#ifdef NH_MT2_CG\n    nh_rnd_draws++;\n#endif\n')
t = (src / 'src/monmove.c').read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); c = t.index('\n', t.index('switch (tmp) { /* for pets, cases 0 and 3 are equivalent */', b))
fm, dc = t[a:b], t[b:c]
def frep(s, old, new):
    assert s.count(old) == 1, old[:80]; return s.replace(old, new)
CG = lambda code: f'\n#ifdef NH_MT2_CG\n{code}\n#endif\n'
fm = frep(fm, '    if ((spw & SPW_HIDESUNDER) && NH_SUMMARY(omx, omy).move_obj_present && rn2(10))\n        return 0; /* do not leave hiding place */\n',
          CG('    FMC(F_CALL);') + '    if ((spw & SPW_HIDESUNDER) && NH_SUMMARY(omx, omy).move_obj_present && rn2(10)) {' + CG('        FMC(F_HIDE_STAY);') + '        return 0; /* do not leave hiding place */\n    }\n')
fm = frep(fm, '    if (mtmp->mconf || (u.uswallow && mtmp == u.ustuck)) {\n        appr = 0;\n',
          '    if (should_see) { ' + CG('FMC(F_SHOULDSEE);') + ' }\n    if (mtmp->mconf || (u.uswallow && mtmp == u.ustuck)) {\n        appr = 0;' + CG('        FMC(F_CONF);') + '\n')
fm = frep(fm, '            register coord *cp = gettrack(omx, omy);\n            if (cp) {\n',
          '            register coord *cp = gettrack(omx, omy);' + CG('            FMC(F_GETTRACK); if (cp) FMC(F_GETTRACK_HIT);') + '            if (cp) {\n')
fm = frep(fm, '    if ((!mtmp->mpeaceful || !rn2(10)) && !Is_rogue_level(&u.uz)) { /* the draw precedes the level test in the original */\n',
          CG('    FMC(appr == 1 ? F_APPR1 : appr == 0 ? F_APPR0 : F_APPRM1);') + '    if ((!mtmp->mpeaceful || !rn2(10)) && !Is_rogue_level(&u.uz)) { /* the draw precedes the level test in the original */\n')
fm = frep(fm, '            in_line = (lined_up(mtmp)\n', CG('            FMC(F_LINED_CALL);') + '            in_line = (lined_up(mtmp)\n')
fm = frep(fm, '        if (appr != 1 || !in_line) {\n            register int pctload = 0;\n',
          CG('        if (in_line) FMC(F_IN_LINE);') + '        if (appr != 1 || !in_line) {\n            register int pctload = 0;' + CG('            FMC(F_LIKES);') + '\n')
fm = frep(fm, '            int mt2_n = nh_mt2_s3 ? mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list) : -1, mt2_i;\n',
          '            int mt2_n = nh_mt2_s3 ? mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list) : -1, mt2_i;' + CG('            if (mt2_n < 0) FMC(F_BOX_CURSOR); else if (nh_mt2_cur_elig) nh_fm_c[F_BOX_OBJS] += mt2_n;'))
fm = fm.replace('                            if (gx == omx && gy == omy) {\n                                mmoved = 3; /* actually unnecessary */\n',
                '                            if (gx == omx && gy == omy) {' + CG('                                FMC(F_TARGET_HERE);') + '                                mmoved = 3; /* actually unnecessary */\n')
fm = fm.replace('            MT2C(C_SEARCH);\n', '            MT2C(C_SEARCH);' + CG('            FMC(F_SEARCH);'))
fm = fm.replace('                            MT2C(C_TARGET);\n', '                            MT2C(C_TARGET);' + CG('                            FMC(F_TARGET);'))
fm = frep(fm, '    if (plain) {\n', CG('    FMC(plain ? F_PLAIN : F_FALLBACK);') + '    if (plain) {\n')
fm = frep(fm, '        if (cand & door_n) {\n', CG('        if (cand & door_n) FMC(F_DOOR_CAND);') + '        if (cand & door_n) {\n')
fm = frep(fm, '            unsigned int dbits = cand & 0x145U;\n            boolean rogue = Is_rogue_level(&u.uz);\n',
          CG('            FMC(F_DIAG_DOOR);') + '            unsigned int dbits = cand & 0x145U;\n            boolean rogue = Is_rogue_level(&u.uz);\n')
fm = frep(fm, '            if ((cand & squeeze_n) && cant_squeeze_thru(mtmp))\n', CG('            if (cand & squeeze_n) FMC(F_SQUEEZE); if (worm_n & cand) FMC(F_WORM);') + '            if ((cand & squeeze_n) && cant_squeeze_thru(mtmp))\n')
fm = frep(fm, '        chi = -1;\n        nidist = dist2(nix, niy, gx, gy);\n',
          CG('        FMC(F_CNT0 + (cnt > 8 ? 8 : cnt)); if (trackmask) FMC(F_TRACKMASK);') + '        chi = -1;\n        nidist = dist2(nix, niy, gx, gy);\n')
fm = frep(fm, '                    if (rn2(4 * (cnt - j)))\n                        goto nxti;\n',
          '                    if (rn2(4 * (cnt - j))) {' + CG('                        FMC(F_TRACKSKIP);') + '                        goto nxti;\n                    }\n')
fm = frep(fm, '    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);\n',
          '    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);' + CG('    FMC(mmoved ? F_MOVED : F_STAY); FMC(appr == 1 ? F_SEL_APPR1 : appr == 0 ? F_SEL_APPR0 : F_SEL_APPRM1);'))
fm = frep(fm, '        if (info[chi] & ALLOW_U) {\n', CG('        if (info[chi] & ALLOW_U) FMC(F_ALLOW_U);') + '        if (info[chi] & ALLOW_U) {\n')
assert fm.count('            mtmp2 = m_at(nix, niy);\n') == 2
fm = fm.replace('            mtmp2 = m_at(nix, niy);\n', CG('            FMC(F_ATTACKM);') + '            mtmp2 = m_at(nix, niy);\n', 1)
fm = frep(fm, '            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) { /* mintrap() without a trap only clears mtrapped (already 0) */\n',
          CG('            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) FMC(F_POST_TRAP);') + '            if (NH_SUMMARY(mtmp->mx, mtmp->my).move_trap_present) { /* mintrap() without a trap only clears mtrapped (already 0) */\n')
fm = frep(fm, '        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) {\n', CG('        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) FMC(F_POST_OBJ);') + '        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) {\n')
fm = frep(fm, '            if (mtmp->mundetected\n                || (mtmp->mcanmove && !mtmp->msleeping && rn2(5)))\n',
          CG('            FMC(F_POST_HIDE);') + '            if (mtmp->mundetected\n                || (mtmp->mcanmove && !mtmp->msleeping && rn2(5)))\n')
# dispatcher
dc = frep(dc, '    if (head_engr) /* wipe_engr_at() is a no-op without an engraving on the level */\n',
          CG('    FMC(F_DC_CALL); if (head_engr) FMC(F_DC_ENGR);') + '    if (head_engr) /* wipe_engr_at() is a no-op without an engraving on the level */\n')
dc = frep(dc, '    if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) <= 36) {\n        if (find_defensive(mtmp)) {\n',
          '    if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) <= 36) {' + CG('        FMC(F_DC_NEAR36);') + '        if (find_defensive(mtmp)) {' + CG('            FMC(F_DC_DEFENSIVE);') + '\n')
dc = frep(dc, '        } else if (find_misc(mtmp)) {\n', '        } else if (find_misc(mtmp)) {' + CG('            FMC(F_DC_MISC);') + '\n')
dc = frep(dc, '        mw_tmp = MON_WEP(mtmp);\n', CG('        FMC(F_DC_WIELD);') + '        mw_tmp = MON_WEP(mtmp);\n')
dc = frep(dc, '                    if (castmu(mtmp, a, FALSE, FALSE)) {\n', CG('                    FMC(F_DC_CAST);') + '                    if (castmu(mtmp, a, FALSE, FALSE)) {\n')
dc = frep(dc, '        if (tmp != 2) {\n            if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) > (BOLT_LIM * BOLT_LIM)) {\n',
          CG('        if (tmp == 2) FMC(F_DC_MMOVE_RET2);') + '        if (tmp != 2) {\n            if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) > (BOLT_LIM * BOLT_LIM)) {' + CG('                FMC(F_DC_RECALC_FAR);') + '\n')
t = t[:a] + fm + dc + t[c:]
k0 = t.index('\ndochug_fast(mtmp)\n')
t = t[:k0] + t[k0:].replace("""            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat)) || find_offensive(mtmp)))
                break;""", """#ifdef NH_MT2_CG
            FMC(F_DC_CASE1); if (!nearby && SPWQ(mdat, SPW_RANGED, ranged_attk(mdat))) FMC(F_DC_CASE1_RANGED); else if (!nearby) FMC(F_DC_FIND_OFFENSIVE);
#endif
            if (!nearby && (SPWQ(mdat, SPW_RANGED, ranged_attk(mdat)) || find_offensive(mtmp)))
                break;""", 1)
(src / 'src/monmove.c').write_text(t)
# draws per eligible move, in movemon's census block
rep('src/mon.c', '            rd = dochugw(mtmp);\n', '            { extern __thread unsigned long long nh_rnd_draws; extern unsigned long long nh_fm_c[64]; unsigned long long d0 = nh_rnd_draws;\n'
    '            rd = dochugw(mtmp);\n'
    f'            if (elig) {{ unsigned long long dd = nh_rnd_draws - d0; nh_fm_c[{IDX["draws"]}] += dd; nh_fm_c[dd == 0 ? {IDX["d0"]} : dd == 1 ? {IDX["d1"]} : dd == 2 ? {IDX["d2"]} : dd == 3 ? {IDX["d3"]} : dd <= 5 ? {IDX["d4_5"]} : dd <= 9 ? {IDX["d6_9"]} : {IDX["d10p"]}]++; }} }}\n')
# dump
rep('src/nle.c', '    fclose(f);\n}\n#endif\n#ifdef NH_MT2_CG', '    { extern unsigned long long nh_fm_c[64]; static const char *fn[] = {' + ','.join(f'"{n}"' for n in NAMES) + '};\n'
    '      int k; for (k = 0; k < (int) (sizeof fn / sizeof fn[0]); k++) fprintf(f, "fm_%s %llu\\n", fn[k], nh_fm_c[k]); }\n    fclose(f);\n}\n#endif\n#ifdef NH_MT2_CG')
print('fast-move census applied', len(NAMES), 'counters')
