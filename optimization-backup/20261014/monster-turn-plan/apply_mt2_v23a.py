"""v2.3a = branch program item 2 (B1): the box gather selects candidate cells branch-free and nh_objcat() becomes table lookups.
Cells: for each box column one 16-byte load of nh_move_objcat[x][ly..], AND the monster's category mask, compare with zero, movemask,
mask to the box rows -> the cells whose objects can match, visited in the same x-then-y order as before (cells with no matching category
were skipped by the old per-cell test; every object they hold fails the per-object test). nh_objcat(o) = class table[oclass] |
otyp table[otyp] | (GEM_CLASS ? non-mineral gem bit[otyp]) | (corpse/tin/egg ? petrifier/lizard/acidic/unknown bit[corpsenm]),
zeroed for ROCK: the same terms as the v2.1 function, evaluated from tables built once (pthread_once). CG builds compare every call
with the v2.1 function (OBJCAT_TAB_MISMATCH)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:90]); (src / p).write_text(t.replace(old, new))
rep('src/mon.c', 'unsigned char\nnh_objcat(const struct obj *o)\n{\n    int t = o->otyp, k = o->oclass, c = 128;\n',
    '''static unsigned char nh_oc_class[MAXOCLASSES], nh_oc_otyp[NUM_OBJECTS], nh_oc_gem[NUM_OBJECTS], nh_oc_dyn[NUM_OBJECTS], nh_oc_rock[NUM_OBJECTS];
static unsigned char nh_oc_corpse[NUMMONS + 1];
static pthread_once_t nh_oc_once = PTHREAD_ONCE_INIT;
static int nh_oc_ready;
static unsigned char nh_objcat_ref(const struct obj *);
static void
nh_objcat_init(void)
{
    int k, t, pm;
    for (k = 0; k < MAXOCLASSES; k++)
        nh_oc_class[k] = (unsigned char) (128 | (k == COIN_CLASS ? 1 : 0)
            | ((k == WEAPON_CLASS || k == ARMOR_CLASS || k == GEM_CLASS || k == FOOD_CLASS) ? 2 : 0)
            | ((k == AMULET_CLASS || k == POTION_CLASS || k == SCROLL_CLASS || k == WAND_CLASS || k == RING_CLASS || k == SPBOOK_CLASS) ? 4 : 0)
            | (k == WAND_CLASS ? 8 : 0) | ((k != BALL_CLASS && k != ROCK_CLASS) ? 64 : 0));
    for (t = 0; t < NUM_OBJECTS; t++) {
        nh_oc_otyp[t] = (unsigned char) (((t == POT_INVISIBILITY || t == POT_SPEED || t == POT_HEALING || t == POT_EXTRA_HEALING
            || t == POT_FULL_HEALING || t == POT_POLYMORPH || t == POT_GAIN_LEVEL || t == POT_PARALYSIS || t == POT_SLEEPING
            || t == POT_ACID || t == POT_CONFUSION || t == POT_BLINDNESS || t == SCR_TELEPORTATION || t == SCR_CREATE_MONSTER
            || t == SCR_EARTH || t == SCR_FIRE || t == AMULET_OF_LIFE_SAVING || t == AMULET_OF_REFLECTION || t == PICK_AXE
            || t == UNICORN_HORN || t == FROST_HORN || t == FIRE_HORN) ? 8 : 0) | (t == BOULDER ? 16 : 0));
        nh_oc_gem[t] = objects[t].oc_material != MINERAL ? 32 : 0;
        nh_oc_dyn[t] = (t == CORPSE || t == TIN || t == EGG) ? 8 : 0;
        nh_oc_rock[t] = t == ROCK ? 0 : 0xff;
    }
    for (pm = 0; pm < NUMMONS; pm++)
        nh_oc_corpse[pm] = (pm < LOW_PM || touch_petrifies(&mons[pm]) || pm == PM_LIZARD || acidic(&mons[pm])) ? 8 : 0;
    nh_oc_corpse[NUMMONS] = 8; /* unknown corpsenm: kept conservatively, as before */
    __atomic_store_n(&nh_oc_ready, 1, __ATOMIC_RELEASE);
}
/* v2.3a: table form of nh_objcat_ref() below (same terms) */
unsigned char
nh_objcat(const struct obj *o)
{
    int t = o->otyp, k = o->oclass, pm = o->corpsenm;
    unsigned int c;
    if (!__atomic_load_n(&nh_oc_ready, __ATOMIC_ACQUIRE)) pthread_once(&nh_oc_once, nh_objcat_init);
    c = nh_oc_class[(unsigned) k < MAXOCLASSES ? k : 0] | nh_oc_otyp[t] | (nh_oc_gem[t] & (unsigned) -(k == GEM_CLASS))
        | (nh_oc_dyn[t] & nh_oc_corpse[(unsigned) pm < NUMMONS ? pm : NUMMONS]);
    c &= nh_oc_rock[t];
#ifdef NH_MT2_CG
    if (c != nh_objcat_ref(o) || (unsigned) k >= MAXOCLASSES) fprintf(stderr, "OBJCAT_TAB_MISMATCH otyp %d class %d corpsenm %d tab %u ref %u\\n", t, k, pm, c, nh_objcat_ref(o));
#endif
    return (unsigned char) c;
}
static unsigned char
nh_objcat_ref(const struct obj *o)
{
    int t = o->otyp, k = o->oclass, c = 128;
''')
t = (src / 'src/mon.c').read_text()
if '#include <pthread.h>' not in t:
    t = t.replace('#include "hack.h"\n', '#include "hack.h"\n#include <pthread.h> /* v2.3a: nh_objcat tables */\n', 1)
    assert '#include <pthread.h>' in t
    (src / 'src/mon.c').write_text(t)
rep('src/monmove.c', '''    unsigned int rows = (2U << hy) - (1U << ly);
    int x, n = 0, i, j;
    struct obj *o, *t;
    if (!nh_fobj_valid) nh_fobj_build();
    if (nh_fobj_count < 0) return -1;
    for (x = lx; x <= hx; x++) {
        unsigned int bits = level.move_columns[x + 1].obj & rows;
        while (bits) {
            int y = __builtin_ctz(bits);
            bits &= bits - 1;
            if (!(nh_move_objcat[x][y] & mm)) continue; /* v2.1: nothing here can pass this monster's interest test */
            for (o = level.objs[x][y]; o; o = o->nexthere) {''', '''    unsigned int rmask = (2U << (hy - ly)) - 1U, cols = 0, cb[2 * SQSRCHRADIUS + 1];
    int x, c, n = 0, i, j;
    struct obj *o, *t;
    __m128i vm = _mm_set1_epi8((char) mm), z = _mm_setzero_si128();
    if (!nh_fobj_valid) nh_fobj_build();
    if (nh_fobj_count < 0 || hx - lx > 2 * SQSRCHRADIUS || hy - ly > 15) return -1; /* v2.3a: larger boxes use the cursor */
    for (x = lx; x <= hx; x++) { /* v2.3a: cells whose category byte meets mm, one compare per column, no per-cell branch */
        __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *) &nh_move_objcat[x][ly]), vm);
        unsigned int b = (~(unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi8(v, z))) & rmask;
        cb[x - lx] = b;
        cols |= (unsigned int) (b != 0) << (x - lx);
    }
    while (cols) {
        unsigned int bits;
        c = __builtin_ctz(cols);
        cols &= cols - 1;
        x = lx + c;
        bits = cb[c];
        while (bits) {
            int y = ly + __builtin_ctz(bits);
            bits &= bits - 1;
            for (o = level.objs[x][y]; o; o = o->nexthere) {''')
print('v2.3a applied')
