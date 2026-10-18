"""ob: the hot per-env tables behind lazy slots (objects 40, obj_descr 41, muse 25, gbuf 15, artilist 31) are allocated
when the context is created, with the same contents the first use would have made; their accessors become plain loads
(every objects[] access tested the slot: inlined copies mispredict when cold, o_init.c:15 0.30% of step mispredicts)."""
import sys
from pathlib import Path
R = Path(sys.argv[1])
def edit(f, old, new, n=1):
    p = R / f; t = p.read_text(); assert t.count(old) == n, (f, old[:70], t.count(old)); p.write_text(t.replace(old, new))
edit('src/o_init.c', '''struct objclass *
nle_objects(void)
{
    if (!nh_cur->nh_lazy[40]) {
        void *p = calloc(NUM_OBJECTS + 1, sizeof(struct objclass));
        memcpy(p, objects_baseline,
               (NUM_OBJECTS + 1) * sizeof(struct objclass));
        nh_cur->nh_lazy[40] = p;
    }
    return (struct objclass *) nh_cur->nh_lazy[40];
}

struct objdescr *
nle_obj_descr(void)
{
    if (!nh_cur->nh_lazy[41]) {
        void *p = calloc(NUM_OBJECTS + 1, sizeof(struct objdescr));
        memcpy(p, obj_descr_baseline,
               (NUM_OBJECTS + 1) * sizeof(struct objdescr));
        nh_cur->nh_lazy[41] = p;
    }
    return (struct objdescr *) nh_cur->nh_lazy[41];
}''', '''void
nh_lazy_init_objects(struct nh_ctx *nh) /* ob: at context creation */
{
    void *p = calloc(NUM_OBJECTS + 1, sizeof(struct objclass));
    memcpy(p, objects_baseline, (NUM_OBJECTS + 1) * sizeof(struct objclass));
    nh->nh_lazy[40] = p;
    p = calloc(NUM_OBJECTS + 1, sizeof(struct objdescr));
    memcpy(p, obj_descr_baseline, (NUM_OBJECTS + 1) * sizeof(struct objdescr));
    nh->nh_lazy[41] = p;
}

struct objclass *
nle_objects(void)
{
    return (struct objclass *) nh_cur->nh_lazy[40];
}

struct objdescr *
nle_obj_descr(void)
{
    return (struct objdescr *) nh_cur->nh_lazy[41];
}''')
edit('src/muse.c', '''static struct musable *
nle_musable(void)
{
    if (!nh_cur->nh_lazy[25]) /* slot 25: muse.c struct musable */
        nh_cur->nh_lazy[25] = calloc(1, sizeof(struct musable));
    return (struct musable *) nh_cur->nh_lazy[25];
}''', '''void
nh_lazy_init_muse(struct nh_ctx *nh) /* ob */
{
    nh->nh_lazy[25] = calloc(1, sizeof(struct musable));
}

static struct musable *
nle_musable(void)
{
    return (struct musable *) nh_cur->nh_lazy[25]; /* slot 25: muse.c struct musable */
}''')
edit('src/display.c', '''static void *
nle_gbuf_blob(void)
{
    if (!nh_cur->nh_lazy[15])
        nh_cur->nh_lazy[15] = calloc(1, sizeof(gbuf_state));
    return nh_cur->nh_lazy[15];
}''', '''void
nh_lazy_init_gbuf(struct nh_ctx *nh) /* ob */
{
    nh->nh_lazy[15] = calloc(1, sizeof(gbuf_state));
}

static void *
nle_gbuf_blob(void)
{
    return nh_cur->nh_lazy[15];
}''')
edit('src/artifact.c', '''static struct artifact *
nle_artilist(void)
{
    if (!nh_cur->nh_lazy[31]) {
        size_t n = sizeof(artilist_baseline) / sizeof(artilist_baseline[0]);
        struct artifact *p = (struct artifact *) calloc(n, sizeof(struct artifact));
        memcpy(p, artilist_baseline, n * sizeof(struct artifact));
        nh_cur->nh_lazy[31] = p;
    }
    return (struct artifact *) nh_cur->nh_lazy[31];
}''', '''void
nh_lazy_init_artilist(struct nh_ctx *nh) /* ob */
{
    size_t n = sizeof(artilist_baseline) / sizeof(artilist_baseline[0]);
    struct artifact *p = (struct artifact *) calloc(n, sizeof(struct artifact));
    memcpy(p, artilist_baseline, n * sizeof(struct artifact));
    nh->nh_lazy[31] = p;
}

static struct artifact *
nle_artilist(void)
{
    return (struct artifact *) nh_cur->nh_lazy[31];
}''')
edit('src/nh_ctx_gen.c', '''    nh_ctx_fixup(nh);
    return nh;
}''', '''    nh_ctx_fixup(nh);
#if !defined(NLE_OBJECTS_GLOBAL) && !defined(NLE_LEVEL_COMPILER)
    { /* ob: hot lazy slots filled now, so their accessors need no first-use test */
        extern void nh_lazy_init_objects(struct nh_ctx *), nh_lazy_init_muse(struct nh_ctx *), nh_lazy_init_gbuf(struct nh_ctx *),
            nh_lazy_init_artilist(struct nh_ctx *);
        nh_lazy_init_objects(nh); nh_lazy_init_muse(nh); nh_lazy_init_gbuf(nh); nh_lazy_init_artilist(nh);
    }
#endif
    return nh;
}''')
print('ob applied')
