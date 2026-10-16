"""Waste census (NH_MT2_CG builds only): executions vs effective executions of the per-pass / per-turn routines outside the fast move."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-headroom-20261015/engines/wc/source')
NAMES = ['mm_pass', 'mm_visit', 'mm_dead', 'mm_slow', 'mm_act', 'mm_noact_pass', 'mm_gd',
         'df_call', 'df_walk', 'df_eff',
         'md_call', 'md_walk', 'md_changed', 'md_immobile', 'md_draws',
         'fo_call', 'fo_early', 'fo_noinv', 'fo_true', 'fo_draws',
         'wc_call', 'wc_same',
         'ns_call', 'ns_eff', 'nf_call', 'nf_full',
         'fl_call', 'fl_early', 'fl_cells', 'fl_bot', 'fl_empty',
         'ds_call', 'ds_nodraw', 'ds_nochange',
         'to_call', 'mc_call', 'mc_walk', 'turns']
IDX = {n: i for i, n in enumerate(NAMES)}
assert len(NAMES) <= 64
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:90]); (src / p).write_text(t.replace(old, new))
I = lambda n: f'WC_{n.upper()}'
CG = lambda code: f'\n#ifdef NH_MT2_CG\n{code}\n#endif\n'

# counters, visible everywhere through hack.h
rep('include/hack.h', '#ifdef NH_MT2_CG\n#define NH_CYC(n) n##_impl\n',
    '#ifdef NH_MT2_CG\nextern unsigned long long nh_wc[64]; extern __thread unsigned long long nh_rnd_draws;\n#define WC(k) (nh_wc[k]++)\n'
    + ''.join(f'#define {I(n)} {i}\n' for n, i in IDX.items()) + '#define NH_CYC(n) n##_impl\n')
rep('src/rnd.c', 'static int\nRND(int x)\n{\n', '#ifdef NH_MT2_CG\n__thread unsigned long long nh_rnd_draws;\n#endif\nstatic int\nRND(int x)\n{\n#ifdef NH_MT2_CG\n    nh_rnd_draws++;\n#endif\n')

# movemon passes
rep('src/mon.c', '    nh_display_sense_recalc();\n    nh_mt2_hero_valid = 0;',
    '#ifdef NH_MT2_CG\n    int wc_act = 0; WC(WC_MM_PASS);\n#endif\n    nh_display_sense_recalc();\n    nh_mt2_hero_valid = 0;')
rep('src/mon.c', '        nmtmp = mtmp->nmon;\n', '        nmtmp = mtmp->nmon;' + CG('        WC(WC_MM_VISIT);'))
rep('src/mon.c', '        if (mtmp->isgd && !mtmp->mx) {\n', '        if (mtmp->isgd && !mtmp->mx) {' + CG('            WC(WC_MM_GD);'))
rep('src/mon.c', '''        if (DEADMONSTER(mtmp))
            continue;

        /* Find a monster that we have not treated yet. */
        if (mtmp->movement < NORMAL_SPEED)
            continue;

        mtmp->movement -= NORMAL_SPEED;
''', '''        if (DEADMONSTER(mtmp)) {
#ifdef NH_MT2_CG
            WC(WC_MM_DEAD);
#endif
            continue;
        }

        /* Find a monster that we have not treated yet. */
        if (mtmp->movement < NORMAL_SPEED) {
#ifdef NH_MT2_CG
            WC(WC_MM_SLOW);
#endif
            continue;
        }

        mtmp->movement -= NORMAL_SPEED;
#ifdef NH_MT2_CG
        WC(WC_MM_ACT); wc_act++;
#endif
''')
rep('src/mon.c', '    dmonsfree();\n\n    /* a monster may have levteleported player -dlc */',
    '#ifdef NH_MT2_CG\n    if (!wc_act) WC(WC_MM_NOACT_PASS);\n#endif\n    dmonsfree();\n\n    /* a monster may have levteleported player -dlc */')

# dmonsfree
rep('src/mon.c', "    buf[0] = '\\0';\n    for (mtmp = &fmon; *mtmp;) {\n        freetmp = *mtmp;\n",
    "    buf[0] = '\\0';" + CG('    WC(WC_DF_CALL); if (iflags.purge_monsters) WC(WC_DF_EFF);')
    + "    for (mtmp = &fmon; *mtmp;) {\n        freetmp = *mtmp;" + CG('        WC(WC_DF_WALK);'))

# mcalcdistress: a monster counts as changed when any field the loop can write moves or a draw is taken
rep('src/mon.c', '''        if (DEADMONSTER(mtmp))
            continue;

        /* must check non-moving monsters once/turn in case they managed''', '''        if (DEADMONSTER(mtmp))
            continue;
#ifdef NH_MT2_CG
        WC(WC_MD_WALK); if (mtmp->data->mmove == 0) WC(WC_MD_IMMOBILE);
        struct { int hp, su, me, bl, fr, ft, fl, cs, cm, ch; struct permonst *d; unsigned long long dr; } wcs =
            { mtmp->mhp, mtmp->mspec_used, mtmp->meating, mtmp->mblinded, mtmp->mfrozen, mtmp->mfleetim, mtmp->mflee,
              mtmp->mcansee, mtmp->mcanmove, mtmp->cham, mtmp->data, nh_rnd_draws };
#endif

        /* must check non-moving monsters once/turn in case they managed''')
rep('src/mon.c', '''        /* FIXME: mtmp->mlstmv ought to be updated here */
    }
}''', '''        /* FIXME: mtmp->mlstmv ought to be updated here */
#ifdef NH_MT2_CG
        if (wcs.hp != mtmp->mhp || wcs.su != mtmp->mspec_used || wcs.me != mtmp->meating || wcs.bl != mtmp->mblinded
            || wcs.fr != mtmp->mfrozen || wcs.ft != mtmp->mfleetim || wcs.fl != mtmp->mflee || wcs.cs != mtmp->mcansee
            || wcs.cm != mtmp->mcanmove || wcs.ch != mtmp->cham || wcs.d != mtmp->data || wcs.dr != nh_rnd_draws) WC(WC_MD_CHANGED);
        nh_wc[WC_MD_DRAWS] += nh_rnd_draws - wcs.dr;
#endif
    }
}''')
rep('src/mon.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAPV(mcalcdistress, (void), (void), mcalcdistress_impl(), nh_cyc_mcalcdistress)\n',
    '#ifdef NH_MT2_CG\nNH_CYC_WRAPV(mcalcdistress, (void), (void), (WC(WC_MD_CALL), WC(WC_TURNS), mcalcdistress_impl()), nh_cyc_mcalcdistress)\n')
rep('src/mon.c', '    int mmove = mon->data->mmove;\n    int mmove_adj;\n', '    int mmove = mon->data->mmove;\n    int mmove_adj;' + CG('    WC(WC_MC_CALL);'))

# find_offensive
rep('src/muse.c', 'boolean\nfind_offensive(mtmp)\nstruct monst *mtmp;\n{',
    '''#ifdef NH_MT2_CG
boolean FDECL(find_offensive_wcimpl, (struct monst *));
boolean
find_offensive(mtmp)
struct monst *mtmp;
{
    unsigned long long d0 = nh_rnd_draws; boolean r; int early = mtmp->mpeaceful || is_animal(mtmp->data) || mindless(mtmp->data) || nohands(mtmp->data);
    WC(WC_FO_CALL); if (early) WC(WC_FO_EARLY); else if (!mtmp->minvent) WC(WC_FO_NOINV);
    r = find_offensive_wcimpl(mtmp); if (r) WC(WC_FO_TRUE); nh_wc[WC_FO_DRAWS] += nh_rnd_draws - d0; return r;
}
#define find_offensive find_offensive_wcimpl
#endif
boolean
find_offensive(mtmp)
struct monst *mtmp;
{''')

# weight_cap: repeated identical results
rep('src/hack.c', '\nint\nweight_cap()\n{', '''
#ifdef NH_MT2_CG
int NDECL(weight_cap_wcimpl);
int
weight_cap()
{
    static int last = -1; int r = weight_cap_wcimpl(); WC(WC_WC_CALL); if (r == last) WC(WC_WC_SAME); last = r; return r;
}
#define weight_cap weight_cap_wcimpl
#endif
int
weight_cap()
{''')

# newsym: effective when the remembered glyph, the lit memory or the displayed glyph changes
rep('src/display.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAPV(newsym, (int, int), (int x, int y), newsym_impl(x, y), nh_cyc_newsym)\n',
    '''#ifdef NH_MT2_CG
void FDECL(newsym_impl, (int, int));
static void nh_wc_newsym(int x, int y)
{
    int g0 = isok(x, y) ? levl[x][y].glyph : 0, w0 = isok(x, y) ? levl[x][y].waslit : 0, s0 = isok(x, y) ? glyph_at(x, y) : 0;
    WC(WC_NS_CALL); newsym_impl(x, y);
    if (isok(x, y) && (g0 != levl[x][y].glyph || w0 != levl[x][y].waslit || s0 != glyph_at(x, y))) WC(WC_NS_EFF);
}
NH_CYC_WRAPV(newsym, (int, int), (int x, int y), nh_wc_newsym(x, y), nh_cyc_newsym)
''')
t = (src / 'src/display.c').read_text()
a = t.index('\nnh_newsym_moved_far(x, y)\n'); b = t.index('\n full:\n', a)
t = t[:a] + t[a:b].replace('    if (!(s & NH_SENSE_VALID)', CG('    WC(WC_NF_CALL);') + '    if (!(s & NH_SENSE_VALID)', 1) + '\n full:' + CG('    WC(WC_NF_FULL);') + t[b + len('\n full:\n'):]
(src / 'src/display.c').write_text(t)

# flush_screen
rep('src/display.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAPV(flush_screen, (int), (int cursor_on_u), flush_screen_impl(cursor_on_u), nh_cyc_flush)\n',
    '''#ifdef NH_MT2_CG
void FDECL(flush_screen_impl, (int));
static void nh_wc_flush(int c)
{
    int x, y, n = 0, early = (c == -1 ? !delay_flushing : delay_flushing) || flushing, bot = context.botl || context.botlx;
    WC(WC_FL_CALL);
    if (early) WC(WC_FL_EARLY);
    else { for (y = 0; y < ROWNO; y++) for (x = gbuf_start[y]; x <= gbuf_stop[y]; x++) n += !!gbuf_changed[y][x];
           nh_wc[WC_FL_CELLS] += n; if (bot) WC(WC_FL_BOT); if (!n && !bot) WC(WC_FL_EMPTY); }
    flush_screen_impl(c);
}
NH_CYC_WRAPV(flush_screen, (int), (int cursor_on_u), nh_wc_flush(cursor_on_u), nh_cyc_flush)
''')

# dosearch0: no draw taken and no map/trap/monster state changed in the 3x3
rep('src/detect.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAP(int, dosearch0, (int), (int aflag), dosearch0_impl(aflag), nh_cyc_dosearch)\n',
    '''#ifdef NH_MT2_CG
int FDECL(dosearch0_impl, (int));
static int nh_wc_dosearch(int a)
{
    unsigned long long d0 = nh_rnd_draws; int r, x, y, ch = 0, g[9], t[9], k;
    for (k = 0, x = u.ux - 1; x <= u.ux + 1; x++) for (y = u.uy - 1; y <= u.uy + 1; y++, k++) { g[k] = isok(x, y) ? levl[x][y].glyph * 64 + levl[x][y].typ : 0; t[k] = isok(x, y) && t_at(x, y) ? t_at(x, y)->tseen : -1; }
    WC(WC_DS_CALL); r = dosearch0_impl(a);
    for (k = 0, x = u.ux - 1; x <= u.ux + 1; x++) for (y = u.uy - 1; y <= u.uy + 1; y++, k++) ch |= g[k] != (isok(x, y) ? levl[x][y].glyph * 64 + levl[x][y].typ : 0) || t[k] != (isok(x, y) && t_at(x, y) ? t_at(x, y)->tseen : -1);
    if (nh_rnd_draws == d0) WC(WC_DS_NODRAW);
    if (nh_rnd_draws == d0 && !ch) WC(WC_DS_NOCHANGE);
    return r;
}
NH_CYC_WRAP(int, dosearch0, (int), (int aflag), nh_wc_dosearch(aflag), nh_cyc_dosearch)
''')
rep('src/timeout.c', 'NH_CYC_WRAPV(nh_timeout, (void), (void), nh_timeout_impl(), nh_cyc_timeout)', 'NH_CYC_WRAPV(nh_timeout, (void), (void), (WC(WC_TO_CALL), nh_timeout_impl()), nh_cyc_timeout)')

# dump
rep('src/nle.c', '    fclose(f);\n}\n#endif\n#ifdef NH_MT2_CG\nstatic nle_ctx_t *FDECL(nle_step_impl',
    '    { static const char *wn[] = {' + ','.join(f'"{n}"' for n in NAMES) + '};\n'
    '      int k; for (k = 0; k < (int) (sizeof wn / sizeof wn[0]); k++) fprintf(f, "wc_%s %llu\\n", wn[k], nh_wc[k]); }\n'
    '    fclose(f);\n}\n#endif\n#ifdef NH_MT2_CG\nstatic nle_ctx_t *FDECL(nle_step_impl')
rep('src/mon.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAPV(mcalcdistress,', '#ifdef NH_MT2_CG\nunsigned long long nh_wc[64];\nNH_CYC_WRAPV(mcalcdistress,')
print('waste census applied', len(NAMES), 'counters')
