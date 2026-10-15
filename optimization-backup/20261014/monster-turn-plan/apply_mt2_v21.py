"""v2.1 = fast move v3 milestone 2: object-interest categories.
nh_objcat(o): superset of every term of m_move_fast's interest test (bit 128 = any non-rock object, for hiders; rocks get 0 because the
search loop skips ROCK first). A per-cell OR (nh_move_objcat) is kept by nh_pile_update (every floor place/remove/replace; restore
re-places all floor objects) and cleared with the pile summaries. The search gathers only objects matching the monster's categories:
any other object would `continue` or fail the interest test, and nothing before that test has side effects, so the objects visited
in fobj order, the draws and every outcome are unchanged. CG builds verify the per-cell bytes against a recomputation."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:90]); (src / p).write_text(t.replace(old, new))

rep('include/nh_ctx_gen.h', '    struct nh_tile_summary g_nh_move_summary[COLNO][ROWNO]; /* global: nh_move_summary */\n',
    '    struct nh_tile_summary g_nh_move_summary[COLNO][ROWNO]; /* global: nh_move_summary */\n'
    '    unsigned char g_nh_move_objcat[COLNO][ROWNO]; /* v2.1: per-cell OR of nh_objcat() over the floor objects */\n')
rep('include/nh_ctx_gen.h', '#define nh_move_summary (nh_cur->g_nh_move_summary)\n',
    '#define nh_move_summary (nh_cur->g_nh_move_summary)\n#define nh_move_objcat (nh_cur->g_nh_move_objcat)\n')

rep('src/mon.c', 'void\nnh_pile_update(int x, int y)\n{\n    struct obj *o; unsigned int f = 0;\n'
    '    if ((unsigned) x >= COLNO || (unsigned) y >= ROWNO) return;\n'
    '    for (o = level.objs[x][y]; o; o = o->nexthere) f |= nh_move_pile(o->otyp);\n',
    '''/* v2.1: interest categories of a floor object for m_move_fast's object search (a superset of each interest term):
   1 coin | 2 practical class | 4 magical class | 8 searches_for_item can want it | 16 boulder | 32 non-mineral gem | 64 cube food |
   128 any non-rock object (hiders). ROCK is 0: the search skips rocks before anything else. */
unsigned char
nh_objcat(const struct obj *o)
{
    int t = o->otyp, k = o->oclass, c = 128;
    if (t == ROCK) return 0;
    if (k == COIN_CLASS) c |= 1;
    if (k == WEAPON_CLASS || k == ARMOR_CLASS || k == GEM_CLASS || k == FOOD_CLASS) c |= 2;
    if (k == AMULET_CLASS || k == POTION_CLASS || k == SCROLL_CLASS || k == WAND_CLASS || k == RING_CLASS || k == SPBOOK_CLASS) c |= 4;
    if (k == WAND_CLASS || t == POT_INVISIBILITY || t == POT_SPEED || t == POT_HEALING || t == POT_EXTRA_HEALING
        || t == POT_FULL_HEALING || t == POT_POLYMORPH || t == POT_GAIN_LEVEL || t == POT_PARALYSIS || t == POT_SLEEPING
        || t == POT_ACID || t == POT_CONFUSION || t == POT_BLINDNESS || t == SCR_TELEPORTATION || t == SCR_CREATE_MONSTER
        || t == SCR_EARTH || t == SCR_FIRE || t == AMULET_OF_LIFE_SAVING || t == AMULET_OF_REFLECTION || t == PICK_AXE
        || t == UNICORN_HORN || t == FROST_HORN || t == FIRE_HORN)
        c |= 8;
    if (t == CORPSE || t == TIN || t == EGG) {
        int pm = o->corpsenm;
        if (pm < LOW_PM || pm >= NUMMONS || touch_petrifies(&mons[pm]) || pm == PM_LIZARD || acidic(&mons[pm]))
            c |= 8; /* stoning cures and petrifiers; an unknown corpsenm is kept conservatively */
    }
    if (t == BOULDER) c |= 16;
    if (k == GEM_CLASS && objects[t].oc_material != MINERAL) c |= 32;
    if (k != BALL_CLASS && k != ROCK_CLASS) c |= 64;
    return (unsigned char) c;
}
void
nh_pile_update(int x, int y)
{
    struct obj *o; unsigned int f = 0, cat = 0;
    if ((unsigned) x >= COLNO || (unsigned) y >= ROWNO) return;
    for (o = level.objs[x][y]; o; o = o->nexthere) { f |= nh_move_pile(o->otyp); cat |= nh_objcat(o); }
    nh_move_objcat[x][y] = (unsigned char) cat;
''')
rep('src/mon.c', '        if (domains & NH_MOVE_PILES) {\n            NH_SUMMARY(x, y).move_pile = 0;\n',
    '        if (domains & NH_MOVE_PILES) {\n            NH_SUMMARY(x, y).move_pile = 0;\n            nh_move_objcat[x][y] = 0;\n')

p = src / 'src/monmove.c'; t = p.read_text()
t = t.replace('static int mt2_box_objects(int, int, int, int, struct obj **);\n',
              'static int mt2_box_objects(int, int, int, int, struct obj **, unsigned char);\nextern unsigned char nh_objcat(const struct obj *);\n', 1)
old_gather = """mt2_box_objects(int lx, int hx, int ly, int hy, struct obj **list)
{"""
assert t.count(old_gather) == 1
t = t.replace(old_gather, """mt2_box_objects(int lx, int hx, int ly, int hy, struct obj **list, unsigned char mm)
{""")
old_cell = """            int y = __builtin_ctz(bits);
            bits &= bits - 1;
            for (o = level.objs[x][y]; o; o = o->nexthere) {
                if (n == MT2_MAXOBJ) return -1;
                list[n++] = o;
            }"""
assert t.count(old_cell) == 1
t = t.replace(old_cell, """            int y = __builtin_ctz(bits);
            bits &= bits - 1;
            if (!(nh_move_objcat[x][y] & mm)) continue; /* v2.1: nothing here can pass this monster's interest test */
            for (o = level.objs[x][y]; o; o = o->nexthere) {
                if (!(nh_objcat(o) & mm)) continue;
                if (n == MT2_MAXOBJ) return -1;
                list[n++] = o;
            }""")
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def frep(s, old, new, count=1):
    assert s.count(old) == count, (s.count(old), old[:90]); return s.replace(old, new)
fm = frep(fm, '            MT2C(C_SEARCH);\n', '''            MT2C(C_SEARCH);
            unsigned char nh_mm = (unsigned char) ((likegold ? 1 : 0) | (likeobjs ? 2 : 0) | (likemagic ? 4 : 0) | (uses_items ? 8 : 0)
                                                   | (likerock ? 16 : 0) | (likegems ? 32 : 0) | (ptr == &mons[PM_GELATINOUS_CUBE] ? 64 : 0)
                                                   | (conceals ? 128 : 0)); /* v2.1: categories this monster's interest test can accept */
#ifdef NH_MT2_CG
            { int bx, by; for (bx = max(1, omx - minr); bx <= min(COLNO - 1, omx + minr); bx++) for (by = max(0, omy - minr); by <= min(ROWNO - 1, omy + minr); by++) {
                struct obj *bo; unsigned int c = 0; for (bo = level.objs[bx][by]; bo; bo = bo->nexthere) c |= nh_objcat(bo);
                if (c != nh_move_objcat[bx][by]) fprintf(stderr, "OBJCAT_MISMATCH %d,%d stored %u computed %u\\n", bx, by, nh_move_objcat[bx][by], c); } }
#endif
''')
fm = frep(fm, 'mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list) : -1, mt2_i;\n', 'mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list, nh_mm) : -1, mt2_i;\n')
first_body = """                MT2C(C_SEARCHOBJ);
                if (otmp->otyp == ROCK)
                    continue;
"""
assert fm.count(first_body) == 2
i = fm.index(first_body)
fm = fm[:i] + first_body + """                if (!(nh_objcat(otmp) & nh_mm)) /* v2.1: cursor path, same filter as the box gather */
                    continue;
""" + fm[i + len(first_body):]
t = t[:a] + fm + t[b:]
p.write_text(t)
print('v2.1 applied')
