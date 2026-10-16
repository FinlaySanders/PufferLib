"""cm: mcalcmove()'s speed arithmetic (MSLOW/MFAST scaling, split into whole NORMAL_SPEED units and remainder) from a table per
(species, mspeed), built once from mons[].mmove with the same expressions; the rn2(NORMAL_SPEED) draw stays. The galloping-steed
case keeps the original code. CG oracle MCM_ORACLE recomputes every call."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/mon.c'; t = p.read_text()
old = '''int mcalcmove(mon) struct monst *mon;
{
    int mmove = mon->data->mmove;
    int mmove_adj;
'''
assert t.count(old) == 1
t = t.replace(old, '''/* cm: mcalcmove() per (species, mspeed) */
static short nh_mcm_base[NUMMONS][4];
static unsigned char nh_mcm_adj[NUMMONS][4];
static pthread_once_t nh_mcm_once = PTHREAD_ONCE_INIT;
static int nh_mcm_ready;
static void
nh_mcm_init(void)
{
    int i, sp, mm;
    for (i = 0; i < NUMMONS; i++)
        for (sp = 0; sp < 4; sp++) {
            mm = mons[i].mmove;
            if (sp == MSLOW)
                mm = (2 * mm + 1) / 3;
            else if (sp == MFAST)
                mm = (4 * mm + 2) / 3;
            nh_mcm_adj[i][sp] = (unsigned char) (mm % NORMAL_SPEED);
            nh_mcm_base[i][sp] = (short) (mm - mm % NORMAL_SPEED);
        }
    __atomic_store_n(&nh_mcm_ready, 1, __ATOMIC_RELEASE);
}

int mcalcmove(mon) struct monst *mon;
{
    int mmove = mon->data->mmove;
    int mmove_adj;

    if (!(mon == u.usteed && u.ugallop && context.mv)) { /* cm */
        int i = (int) (mon->data - mons), sp = mon->mspeed;
        if (!__atomic_load_n(&nh_mcm_ready, __ATOMIC_ACQUIRE))
            pthread_once(&nh_mcm_once, nh_mcm_init);
#ifdef NH_MT2_CG
        {
            int r = mmove;
            if (sp == MSLOW) r = (2 * r + 1) / 3;
            else if (sp == MFAST) r = (4 * r + 2) / 3;
            if (r - r % NORMAL_SPEED != nh_mcm_base[i][sp] || r % NORMAL_SPEED != nh_mcm_adj[i][sp])
                fprintf(stderr, "MCM_ORACLE pm %d speed %d\\n", i, sp);
        }
#endif
        mmove = nh_mcm_base[i][sp];
        mmove_adj = nh_mcm_adj[i][sp];
#ifdef NH_RNG_LEAN
        if (mmove_adj && rn2(NORMAL_SPEED) < mmove_adj)
#else
        if (rn2(NORMAL_SPEED) < mmove_adj)
#endif
            mmove += NORMAL_SPEED;
        return mmove;
    }
''')
p.write_text(t); print('cm applied')
