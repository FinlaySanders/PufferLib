"""v2.2c = v2.2b (movers array) with branch-free bookkeeping: the turn-start rebuild and the per-pass compaction store every
monster and advance by the predicate (no data-dependent branch); somebody_can_move is set branch-free; array mode prefetches two
lines of the next member. v2.2b lost 1.2% to +25 mispredicts/step from branchy rebuild/compaction (BRANCH_FRONTEND_PLAN.md item 1).
Original v2.2b notes: movement passes visit only monsters that can act.
At turn start (the mcalcmove loop) nh_movers[] gets, in fmon order, every live monster with movement >= NORMAL_SPEED plus every
vault guard. Invariant while nh_movers_valid: every fmon monster the original pass would not skip (guard, or live with movement >= 12)
is in the array, in fmon order. Writers: movement rises only in the turn-start loop (every other writer lowers it); fmon changes only
at makemon/clone_mon/mon_arrive/replmon insertions, relmon removal, dmonsfree frees, level save/free and restore -- each clears
nh_movers_valid. A pass in array mode reads the original's next pointer (mtmp->nmon) before each action; if anything clears
nh_movers_valid during an action the pass continues from that pointer exactly as the original would. After a complete array pass the
array is compacted (drop live monsters below 12 and dead non-guards) before dmonsfree, so dmonsfree there frees no member.
CG builds check the invariant against fmon at every array-mode pass start and end (MOVERS_ORACLE)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:90]); (src / p).write_text(t.replace(old, new))
rep('include/nh_ctx_gen.h', '    unsigned char g_nh_move_objcat[COLNO][ROWNO]; /* v2.1: per-cell OR of nh_objcat() over the floor objects */\n',
    '    unsigned char g_nh_move_objcat[COLNO][ROWNO]; /* v2.1: per-cell OR of nh_objcat() over the floor objects */\n'
    '    struct monst *g_nh_movers[129]; int g_nh_movers_n, g_nh_movers_valid; /* v2.2c: this turn\'s possible movers, fmon order */\n')
rep('include/nh_ctx_gen.h', '#define nh_move_objcat (nh_cur->g_nh_move_objcat)\n',
    '#define nh_move_objcat (nh_cur->g_nh_move_objcat)\n#define nh_movers (nh_cur->g_nh_movers)\n#define nh_movers_n (nh_cur->g_nh_movers_n)\n'
    '#define nh_movers_valid (nh_cur->g_nh_movers_valid)\n')

# turn start: build
rep('src/allmain.c', '''                    for (mtmp = fmon; mtmp; mtmp = mtmp->nmon) {
                        __builtin_prefetch(mtmp->nmon); /* v1.8 */
                        mtmp->movement += mcalcmove(mtmp);
                    }
''', '''                    nh_movers_n = 0; nh_movers_valid = 1; /* v2.2b */
                    for (mtmp = fmon; mtmp; mtmp = mtmp->nmon) {
                        __builtin_prefetch(mtmp->nmon); /* v1.8 */
                        mtmp->movement += mcalcmove(mtmp);
                        nh_movers[nh_movers_n < 128 ? nh_movers_n : 128] = mtmp; /* v2.2c: branch-free append */
                        nh_movers_n += (int) mtmp->isgd | ((mtmp->movement >= NORMAL_SPEED) & (mtmp->mhp >= 1));
                    }
                    if (nh_movers_n > 128) nh_movers_valid = 0;
''')

# invalidation at every fmon writer
for p, old in [('src/makemon.c', '    m2->nmon = fmon;\n    fmon = m2;\n'), ('src/makemon.c', '    mtmp->nmon = fmon;\n    fmon = mtmp;\n    mtmp->m_id = context.ident++;\n'),
               ('src/dog.c', '    mtmp->nmon = fmon;\n    fmon = mtmp;\n    if (mtmp->isshk)\n'), ('src/mon.c', '    mtmp2->nmon = fmon;\n    fmon = mtmp2;\n'),
               ('src/mon.c', '    if (mon == fmon) {\n        fmon = fmon->nmon;\n'), ('src/save.c', '        fmon = 0;\n        ftrap = 0;\n'),
               ('src/save.c', '    fobj = (struct obj *) 0;\n    fmon = (struct monst *) 0;\n'), ('src/restore.c', '    fmon = restmonchn(fd, ghostly);\n')]:
    rep(p, old, '    nh_movers_valid = 0; /* v2.2b: fmon changes */\n' + old)

# dmonsfree: freeing anything clears the array
rep('src/mon.c', '    if (count != iflags.purge_monsters) {\n        describe_level(buf);\n',
    '    if (count)\n        nh_movers_valid = 0; /* v2.2b: freed monsters may be in nh_movers */\n    if (count != iflags.purge_monsters) {\n        describe_level(buf);\n')

# movemon: array mode
oracle = r'''
#ifdef NH_MT2_CG
static void
nh_movers_oracle(const char *when)
{
    struct monst *m; int i, found;
    if (!nh_movers_valid) return;
    for (m = fmon; m; m = m->nmon)
        if (m->isgd || (m->movement >= NORMAL_SPEED && !DEADMONSTER(m))) {
            for (found = i = 0; i < nh_movers_n; i++) found |= nh_movers[i] == m;
            if (!found) fprintf(stderr, "MOVERS_ORACLE %s missing %s movement %d\n", when, m->data->mname, m->movement);
        }
    for (i = 0; i < nh_movers_n; i++) {
        for (found = 0, m = fmon; m; m = m->nmon) found |= nh_movers[i] == m;
        if (!found) fprintf(stderr, "MOVERS_ORACLE %s stale entry %d\n", when, i);
        if (i && nh_movers[i] == nh_movers[i - 1]) fprintf(stderr, "MOVERS_ORACLE %s duplicate %d\n", when, i);
    }
    { int last = -1; for (i = 0, m = fmon; m; m = m->nmon, i++) { int j; for (j = 0; j < nh_movers_n; j++) if (nh_movers[j] == m) { if (j < last) fprintf(stderr, "MOVERS_ORACLE %s order\n", when); last = j; } } }
}
#endif
'''
rep('src/mon.c', '#ifdef NH_MT2_CG\nNH_CYC_WRAP(int, movemon, (void), (void), movemon_impl(), nh_cyc_movemon)\n#endif\n',
    oracle + '#ifdef NH_MT2_CG\nNH_CYC_WRAP(int, movemon, (void), (void), movemon_impl(), nh_cyc_movemon)\n#endif\n')
rep('src/mon.c', '''    register struct monst *mtmp, *nmtmp;
    register boolean somebody_can_move = FALSE;
''', '''    register struct monst *mtmp, *nmtmp, *nh_ln = (struct monst *) 0;
    register boolean somebody_can_move = FALSE;
    int nh_arr = nh_movers_valid, nh_ai = 0, nh_keep = 0; /* v2.2b: array mode while the movers invariant holds */
''')
rep('src/mon.c', '    for (mtmp = fmon; mtmp; mtmp = nmtmp) {\n        /* end monster movement early if hero is flagged to leave the level */\n',
    '''#ifdef NH_MT2_CG
    nh_movers_oracle("start");
#endif
    /* v2.2b: after any iteration that cleared nh_movers_valid, continue from the original's next pointer */
    for (mtmp = nh_arr ? (nh_movers_n ? nh_movers[0] : (struct monst *) 0) : fmon; mtmp;
         mtmp = (nh_arr && !nh_movers_valid) ? (nh_arr = 0, nh_ln) : nmtmp) {
        /* end monster movement early if hero is flagged to leave the level */
''')
rep('src/mon.c', '        nmtmp = mtmp->nmon;\n        if (nmtmp) { __builtin_prefetch(nmtmp); __builtin_prefetch((const char *) nmtmp + 64); } /* v1.8: next monster, no semantic effect */\n',
    '''        nmtmp = mtmp->nmon;
        if (nh_arr) { /* v2.2b */
            nh_ln = nmtmp;
            nmtmp = ++nh_ai < nh_movers_n ? nh_movers[nh_ai] : (struct monst *) 0;
            if (nmtmp) { __builtin_prefetch(nmtmp); __builtin_prefetch((const char *) nmtmp + 64); }
        } else if (nmtmp) { __builtin_prefetch(nmtmp); __builtin_prefetch((const char *) nmtmp + 64); } /* v1.8: next monster, no semantic effect */
''')
rep('src/mon.c', '''    /* remove dead monsters; dead vault guard will be left at <0,0>
       if temporary corridor out of vault hasn't been removed yet */
    dmonsfree();
''', '''    if (nh_arr && nh_movers_valid) { /* v2.2b: drop members that cannot act again this turn, and the dead (dmonsfree frees them) */
        int i, n = 0;
        for (i = 0; i < nh_movers_n; i++) {
            struct monst *m = nh_movers[i];
            nh_movers[n] = m; /* v2.2c: branch-free compaction */
            n += (int) m->isgd | ((m->movement >= NORMAL_SPEED) & (m->mhp >= 1));
        }
        nh_movers_n = n; nh_keep = 1;
    }
    /* remove dead monsters; dead vault guard will be left at <0,0>
       if temporary corridor out of vault hasn't been removed yet */
    dmonsfree();
    if (nh_keep) nh_movers_valid = 1; /* v2.2b: dmonsfree freed no member */
#ifdef NH_MT2_CG
    nh_movers_oracle("end");
#endif
''')
rep('src/mon.c', '        mtmp->movement -= NORMAL_SPEED;\n        if (mtmp->movement >= NORMAL_SPEED)\n            somebody_can_move = TRUE;\n',
    '        mtmp->movement -= NORMAL_SPEED;\n        somebody_can_move |= (mtmp->movement >= NORMAL_SPEED); /* v2.2c: branch-free */\n')
print('v2.2c applied')
