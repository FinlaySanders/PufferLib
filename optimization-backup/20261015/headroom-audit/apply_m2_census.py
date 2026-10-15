"""M2 census (NH_MT2_CG only, reads only): for every object search in the fast move —
 box_nonrock: non-rock objects in the initial search box (what per-column bitmaps could see)
 cat_match: of those, objects whose static category intersects the monster's interest categories (bitmap-realisable superset)
 iter / prefilter / interest: loop iterations, objects passing the loop's dynamic filters (m_at, pool/lava), objects passing the
   interest OR-chain (touch_artifact not called)
 skip_ideal: searches where no object passes the interest test (the search has no effect: exact skip bound)
 skip_cat: searches where no box object matches by category (skip decidable from bitmaps alone)
 box_empty: searches with no non-rock object in the box at all"""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-headroom-20261015/engines/fmc/source')
NAMES = ['searches', 'box_nonrock', 'cat_match', 'iter', 'prefilter', 'interest', 'skip_ideal', 'skip_cat', 'box_empty',
         'iter_in_skip_ideal', 'iter_in_skip_cat', 'monmask_all', 'retry_gold']
IDX = {n: i for i, n in enumerate(NAMES)}
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:80]); (src / p).write_text(t.replace(old, new))

helpers = r'''
unsigned long long nh_m2_c[16];
#define M2C(k) do { if (nh_mt2_cur_elig) nh_m2_c[k]++; } while (0)
#define M2ADD(k, v) do { if (nh_mt2_cur_elig) nh_m2_c[k] += (v); } while (0)
enum { M2CAT_COIN = 1, M2CAT_PRACT = 2, M2CAT_MAGIC = 4, M2CAT_USES = 8, M2CAT_BOULDER = 16, M2CAT_GEM = 32, M2CAT_CUBE = 64 };
static int m2_corpse_cat(int pm) { /* corpse/tin/egg types searches_for_item can want: petrifiers, lizard, acidic */
    if (pm < LOW_PM || pm >= NUMMONS) return 0;
    return (touch_petrifies(&mons[pm]) || pm == PM_LIZARD || acidic(&mons[pm])) ? M2CAT_USES : 0;
}
static int m2_objcat(struct obj *o) {
    int c = 0, t = o->otyp;
    if (o->oclass == COIN_CLASS) c |= M2CAT_COIN;
    if (o->oclass == WEAPON_CLASS || o->oclass == ARMOR_CLASS || o->oclass == GEM_CLASS || o->oclass == FOOD_CLASS) c |= M2CAT_PRACT;
    if (o->oclass == AMULET_CLASS || o->oclass == POTION_CLASS || o->oclass == SCROLL_CLASS || o->oclass == WAND_CLASS
        || o->oclass == RING_CLASS || o->oclass == SPBOOK_CLASS) c |= M2CAT_MAGIC;
    if (o->oclass == WAND_CLASS || t == POT_INVISIBILITY || t == POT_SPEED || t == POT_HEALING || t == POT_EXTRA_HEALING
        || t == POT_FULL_HEALING || t == POT_POLYMORPH || t == POT_GAIN_LEVEL || t == POT_PARALYSIS || t == POT_SLEEPING
        || t == POT_ACID || t == POT_CONFUSION || t == POT_BLINDNESS || t == SCR_TELEPORTATION || t == SCR_CREATE_MONSTER
        || t == SCR_EARTH || t == SCR_FIRE || t == AMULET_OF_LIFE_SAVING || t == AMULET_OF_REFLECTION || t == PICK_AXE
        || t == UNICORN_HORN || t == FROST_HORN || t == FIRE_HORN) c |= M2CAT_USES;
    if (t == CORPSE || t == TIN || t == EGG) c |= m2_corpse_cat(o->corpsenm);
    if (t == BOULDER) c |= M2CAT_BOULDER;
    if (o->oclass == GEM_CLASS && objects[t].oc_material != MINERAL) c |= M2CAT_GEM;
    if (o->oclass != BALL_CLASS && o->oclass != ROCK_CLASS) c |= M2CAT_CUBE;
    return c;
}
'''
rep('src/monmove.c', '#define FMC(k) do { if (nh_mt2_cur_elig) nh_fm_c[k]++; } while (0)\n',
    '#define FMC(k) do { if (nh_mt2_cur_elig) nh_fm_c[k]++; } while (0)\n' + helpers + ''.join(f'#define M2_{n.upper()} {i}\n' for n, i in IDX.items()))

t = (src / 'src/monmove.c').read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def frep(s, old, new, count=1):
    assert s.count(old) == count, (s.count(old), old[:90]); return s.replace(old, new)
CG = lambda code: f'\n#ifdef NH_MT2_CG\n{code}\n#endif\n'
fm = frep(fm, '        register int minr = SQSRCHRADIUS; /* not too far away */\n',
          '        register int minr = SQSRCHRADIUS; /* not too far away */' + CG('        int m2_int = 0, m2_cat = 0, m2_nonrock = 0; unsigned long long m2_it0 = 0; int m2_active = 0;'))
fm = frep(fm, '            MT2C(C_SEARCH);\n', '            MT2C(C_SEARCH);' + CG(
    '            if (m2_active) M2C(M2_RETRY_GOLD);\n'
    '            m2_active = 1; m2_int = m2_cat = m2_nonrock = 0; m2_it0 = nh_m2_c[M2_ITER]; M2C(M2_SEARCHES);\n'
    '            { int mm = (likegold ? M2CAT_COIN : 0) | (likeobjs ? M2CAT_PRACT : 0) | (likemagic ? M2CAT_MAGIC : 0) | (uses_items ? M2CAT_USES : 0)\n'
    '                       | (likerock ? M2CAT_BOULDER : 0) | (likegems ? M2CAT_GEM : 0) | (ptr == &mons[PM_GELATINOUS_CUBE] ? M2CAT_CUBE : 0);\n'
    '              int bx, by; struct obj *bo; if (conceals) { mm = ~0; M2C(M2_MONMASK_ALL); }\n'
    '              for (bx = max(1, omx - minr); bx <= min(COLNO - 1, omx + minr); bx++) for (by = max(0, omy - minr); by <= min(ROWNO - 1, omy + minr); by++)\n'
    '                  for (bo = level.objs[bx][by]; bo; bo = bo->nexthere) { if (bo->otyp == ROCK) continue; m2_nonrock++; if (m2_objcat(bo) & mm) m2_cat++; } }'))
fm = frep(fm, '                MT2C(C_SEARCHOBJ);\n', '                MT2C(C_SEARCHOBJ);' + CG('                M2C(M2_ITER);'), 2)
fm = frep(fm, '                    if (((likegold && otmp->oclass == COIN_CLASS)\n', CG(
    '                    M2C(M2_PREFILTER);\n'
    '                    if ((likegold && otmp->oclass == COIN_CLASS) || (likeobjs && index(practical, otmp->oclass) && (otmp->otyp != CORPSE || (ptr->mlet == S_NYMPH && !is_rider(&mons[otmp->corpsenm]))))\n'
    '                        || (likemagic && index(magical, otmp->oclass)) || (uses_items && searches_for_item(mtmp, otmp)) || (likerock && otmp->otyp == BOULDER)\n'
    '                        || (likegems && otmp->oclass == GEM_CLASS && objects[otmp->otyp].oc_material != MINERAL) || (conceals && !cansee(otmp->ox, otmp->oy))\n'
    '                        || (ptr == &mons[PM_GELATINOUS_CUBE] && !index(indigestion, otmp->oclass) && !(otmp->otyp == CORPSE && touch_petrifies(&mons[otmp->corpsenm]))))\n'
    '                    { M2C(M2_INTEREST); m2_int = 1; }') + '                    if (((likegold && otmp->oclass == COIN_CLASS)\n', 2)
fm = frep(fm, '        } else if (likegold) {\n', CG(
    '        if (m2_active) { unsigned long long it = nh_m2_c[M2_ITER] - m2_it0; M2ADD(M2_BOX_NONROCK, m2_nonrock); M2ADD(M2_CAT_MATCH, m2_cat);\n'
    '            if (!m2_nonrock) M2C(M2_BOX_EMPTY); if (!m2_int) { M2C(M2_SKIP_IDEAL); M2ADD(M2_ITER_IN_SKIP_IDEAL, it); }\n'
    '            if (!m2_cat) { M2C(M2_SKIP_CAT); M2ADD(M2_ITER_IN_SKIP_CAT, it); } m2_active = 0; }') + '        } else if (likegold) {\n')
t = t[:a] + fm + t[b:]
(src / 'src/monmove.c').write_text(t)
rep('src/nle.c', '      int k; for (k = 0; k < (int) (sizeof fn / sizeof fn[0]); k++) fprintf(f, "fm_%s %llu\\n", fn[k], nh_fm_c[k]); }\n',
    '      int k; for (k = 0; k < (int) (sizeof fn / sizeof fn[0]); k++) fprintf(f, "fm_%s %llu\\n", fn[k], nh_fm_c[k]); }\n'
    '    { extern unsigned long long nh_m2_c[16]; static const char *mn[] = {' + ','.join(f'"{n}"' for n in NAMES) + '};\n'
    '      int k; for (k = 0; k < (int) (sizeof mn / sizeof mn[0]); k++) fprintf(f, "m2_%s %llu\\n", mn[k], nh_m2_c[k]); }\n')
print('M2 census applied')
