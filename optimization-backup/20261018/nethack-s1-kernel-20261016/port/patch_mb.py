"""mb: mispredict batch for the monster subsystem (PEBS per-branch attribution, gold/base). Each rewrite keeps every side effect and
draw: only pure, cheap, safe-to-read terms are evaluated eagerly or reordered.
 dochugw: (occupation && near) as one bit, before dochug() for already_saw_mon and again after it for the stop test.
 dochug_fast: the wield block tests inrange (rarely true) first.
 nh_lined_geom: one bitwise expression.  mt2_in_shop: corridor / room without a branch (shared cells keep in_rooms()).
 entry: leprechaun and track conditions as one test each.  search gather: fixed 11-column loop, columns past hx masked.
 window: no guard on diagonal candidates; worm_cross() only when the level has a long worm (nh_any_worm: recomputed at each
 movemon() pass, set by initworm(), the only way a worm appears mid-pass; without one no monster occupies two cells).
 selection: reservoir pick and approach/flee reduction choice by cmov.  mcalcdistress: the immobile block behind one combined test."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, pairs, region=None):
    p = s / rel; t = p.read_text()
    a, b = (0, len(t)) if region is None else (t.index(region[0]), t.index(region[1]))
    seg = t[a:b]
    for old, new in pairs:
        assert seg.count(old) == 1, (rel, seg.count(old), old[:90]); seg = seg.replace(old, new)
    p.write_text(t[:a] + seg + t[b:])
edit('include/nh_ctx_gen.h', [
    ('int g_nh_movers_n, g_nh_movers_valid;', 'int g_nh_movers_n, g_nh_movers_valid; int g_nh_any_worm; /* mb */'),
    ('#define nh_movers_valid (nh_cur->g_nh_movers_valid)\n', '#define nh_movers_valid (nh_cur->g_nh_movers_valid)\n#define nh_any_worm (nh_cur->g_nh_any_worm)\n')])
edit('src/worm.c', [
    ('        wheads[wnum] = seg;\n', '        wheads[wnum] = seg;\n        nh_any_worm = 1; /* mb */\n'),
    ('        wtails[wnum] = wheads[wnum] = seg = newseg();\n', '        wtails[wnum] = wheads[wnum] = seg = newseg();\n        nh_any_worm = 1; /* mb */\n')])
edit('src/mon.c', [
    ('    nh_display_sense_recalc();\n', '''    nh_display_sense_recalc();
    { /* mb: does any long worm have segments on this level */
        int wi;
        nh_any_worm = 0;
        for (wi = 1; wi < MAX_NUM_WORMS; wi++)
            nh_any_worm |= nh_cur->g_worm_c_wheads[wi] != 0;
    }
'''),
    ('''        if (mtmp->data->mmove == 0) {
            if (vision_full_recalc)
                vision_recalc(0);
            if ((mtmp->data->mlet == S_EEL || nh_typ_liquidish(TYP_AT(mtmp->mx, mtmp->my))) && minliquid(mtmp)) /* minliquid()'s first test, inlined */
                continue;
        }''', '''        { /* mb: one test for the immobile block; its two inner tests are pure (vision_recalc does not change mlet or terrain) */
            int liq = (mtmp->data->mlet == S_EEL) | nh_typ_liquidish(TYP_AT(mtmp->mx, mtmp->my));
            if ((mtmp->data->mmove == 0) & ((vision_full_recalc != 0) | liq)) {
                if (vision_full_recalc)
                    vision_recalc(0);
                if (liq && minliquid(mtmp)) /* minliquid()'s first test, inlined */
                    continue;
            }
        }''')])
mm = ('src/monmove.c',)
edit('src/monmove.c', [
    ('''    boolean already_saw_mon = (!occupation || distu(x, y) > (BOLT_LIM + 1) * (BOLT_LIM + 1)) ? 0 : canspotmon(mtmp); /* unread beyond that range */''',
     '''    boolean already_saw_mon = ((occupation != 0) & (distu(x, y) <= (BOLT_LIM + 1) * (BOLT_LIM + 1))) ? canspotmon(mtmp) : 0; /* mb: one bit; unread beyond that range */'''),
    ('''    if (occupation && !rd && !Confusion && (!mtmp->mpeaceful || Hallucination)
        /* it's close enough to be a threat */
        && distu(x, y) <= (BOLT_LIM + 1) * (BOLT_LIM + 1)
        /* and either couldn't see it before, or it was too far away */''',
     '''    if (((occupation != 0) & (distu(x, y) <= (BOLT_LIM + 1) * (BOLT_LIM + 1))) && !rd && !Confusion && (!mtmp->mpeaceful || Hallucination) /* mb: one bit, read after dochug() (it can end the occupation or move the hero) */
        /* and either couldn't see it before, or it was too far away */'''),
    ('''    return (dx || dy) && (!dx || !dy || ax == ay) && (ax > ay ? ax : ay) < BOLT_LIM;''',
     '''    return ((dx | dy) != 0) & ((dx == 0) | (dy == 0) | (ax == ay)) & ((ax > ay ? ax : ay) < BOLT_LIM); /* mb */'''),
    ('''    int rno = NH_TILE(x, y).roomno;
    if (rno == NO_ROOM) return 0;
    if (rno >= ROOMOFFSET) return rooms[rno - ROOMOFFSET].rtype >= SHOPBASE;
    return *in_rooms(x, y, SHOPBASE) != '\\0';''',
     '''    int rno = NH_TILE(x, y).roomno;
    if (__builtin_expect((unsigned) (rno - 1) < (unsigned) (ROOMOFFSET - 1), 0)) /* mb: shared cells keep in_rooms() */
        return *in_rooms(x, y, SHOPBASE) != '\\0';
    return (rno >= ROOMOFFSET) & (rooms[rno >= ROOMOFFSET ? rno - ROOMOFFSET : 0].rtype >= SHOPBASE);'''),
    ('''        if ((spw & SPW_LEPRECHAUN) && (appr == 1)) {''', '''        if (((spw & SPW_LEPRECHAUN) != 0) & (appr == 1)) { /* mb */'''),
    ('''        if (!should_see && ((uwep && uwep->oartifact == ART_EXCALIBUR) || (spw & SPW_HASEYES)) && nh_track_near[omx + 1][omy + 1]) {''',
     '''        if ((!should_see) & ((uwep && uwep->oartifact == ART_EXCALIBUR) | ((spw & SPW_HASEYES) != 0)) & (nh_track_near[omx + 1][omy + 1] != 0)) { /* mb */'''),
    ('''        if (cand & 0x145U) { /* v2.3d: NODIAG species have no diagonal candidates here */''',
     '''        { /* mb: no guard on diagonal candidates; the squeeze and worm tests fire on their own bits */'''),
    ('''            worm_n &= cand;
            while (worm_n) {''', '''#ifdef NH_MT2_CG
            if (!nh_any_worm) {
                unsigned int wv = worm_n & cand;
                while (wv) {
                    int wb = __builtin_ctz(wv);
                    wv &= wv - 1;
                    if (worm_cross(omx, omy, omx - 1 + wb / 3, omy - 1 + wb % 3)) fprintf(stderr, "MB_ORACLE worm_cross true without a worm\\n");
                }
            }
#endif
            worm_n &= cand & (0U - (unsigned int) nh_any_worm); /* mb: no long worm on the level, worm_cross() is FALSE everywhere */
            while (worm_n) {'''),
    ('''                for (c = cand; c; c &= c - 1) { int bt = __builtin_ctz(c); k++; if (!rn2(k)) best = bt; }''',
     '''                for (c = cand; c; c &= c - 1) { int bt = __builtin_ctz(c), r = rn2(++k); best = r ? best : bt; } /* mb: cmov */'''),
    ('''                    int l;
                    VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                    if (k4a > 0) {
                        __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                        l = __builtin_ctz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, nh_hmin16(K1)))) >> 1;
                    } else {
                        __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                        l = (31 - __builtin_clz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, nh_hmax16(K2))))) >> 1;
                    }''', '''                    int l, l1, l2; /* mb: both reductions, the approach/flee choice by cmov */
                    __m128i K1, K2;
                    VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                    K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                    K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                    l1 = __builtin_ctz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, nh_hmin16(K1)))) >> 1;
                    l2 = (31 - __builtin_clz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, nh_hmax16(K2))))) >> 1;
                    l = k4a > 0 ? l1 : l2;'''),
    ('''    for (x = lx; x <= hx; x++) { /* v2.3a: cells whose category byte meets mm, one compare per column, no per-cell branch */
        __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *) &nh_move_objcat[x][ly]), vm);
        unsigned int b = (~(unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi8(v, z))) & rmask;
        cb[x - lx] = b;
        cols |= (unsigned int) (b != 0) << (x - lx);
    }''', '''    for (c = 0; c < 2 * SQSRCHRADIUS + 1; c++) { /* mb: fixed trip count; columns past hx re-read hx and are masked */
        int in = lx + c <= hx, xc = in ? lx + c : hx;
        __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *) &nh_move_objcat[xc][ly]), vm);
        unsigned int b = (~(unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi8(v, z))) & rmask & (0U - (unsigned int) in);
        cb[c] = b;
        cols |= (unsigned int) (b != 0) << c;
    }''')])
# the wield reorder only in dochug_fast
edit('src/monmove.c', [
    ('''    if ((!mtmp->mpeaceful || Conflict) && inrange''', '''    if (inrange && (!mtmp->mpeaceful || Conflict) /* mb: the rarely true term first */''')],
    region=('\ndochug_fast(mtmp)\n', '\nm_digweapon_check('))
print('mb applied')
