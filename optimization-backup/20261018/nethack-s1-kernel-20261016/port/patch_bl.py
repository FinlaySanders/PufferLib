"""bl: money_cnt(invent) (gold on the status line, the score, update_blstats: ~15 full inventory walks per agent step when
the hero carries no gold) read from the cached inventory walk that inv_weight() already keeps (same invalidation points:
the weight cache depends on coin quantities too). The walk records the first coin stack's quantity, as money_cnt() returns.
CG builds compare with money_cnt(invent) (BL_ORACLE)."""
import sys
from pathlib import Path
R = Path(sys.argv[1])
def edit(f, old, new, n=1):
    p = R / f; t = p.read_text(); assert t.count(old) == n, (f, old[:60], t.count(old)); p.write_text(t.replace(old, new))
edit('include/nh_ctx_gen.h', '    long g_nh_invwt_boulder; /* global: nh_invwt_boulder */',
     '    long g_nh_invwt_boulder; /* global: nh_invwt_boulder */\n    long g_nh_invgold; /* bl */')
edit('include/nh_ctx_gen.h', '#define nh_invwt_boulder (nh_cur->g_nh_invwt_boulder)',
     '#define nh_invwt_boulder (nh_cur->g_nh_invwt_boulder)\n#define nh_invgold (nh_cur->g_nh_invgold)')
edit('src/hack.c', '''    if (!nh_invwt_valid) {
        long nb = 0, b = 0;
        for (otmp = invent; otmp; otmp = otmp->nobj) {
            if (otmp->oclass == COIN_CLASS)
                nb += (long) (((long) otmp->quan + 50L) / 100L);
            else if (otmp->otyp == BOULDER)
                b += (long) otmp->owt;
            else
                nb += (long) otmp->owt;
        }
        nh_invwt_nb = nb;
        nh_invwt_boulder = b;
        nh_invwt_valid = 1;
    }
''', '''    if (!nh_invwt_valid)
        nh_invwt_fill();
''')
edit('src/hack.c', '''inv_weight()
{''', '''nh_invwt_fill()
{
    register struct obj *otmp;
    long nb = 0, b = 0, g = 0;
    int gf = 0;

    for (otmp = invent; otmp; otmp = otmp->nobj) {
        if (otmp->oclass == COIN_CLASS) {
            nb += (long) (((long) otmp->quan + 50L) / 100L);
            g = gf ? g : otmp->quan; /* bl: money_cnt() returns the first coin stack */
            gf = 1;
        } else if (otmp->otyp == BOULDER)
            b += (long) otmp->owt;
        else
            nb += (long) otmp->owt;
    }
    nh_invwt_nb = nb;
    nh_invwt_boulder = b;
    nh_invgold = g;
    nh_invwt_valid = 1;
}

/* bl: money_cnt(invent) from the inventory walk cache */
long
nh_money_invent()
{
    if (!nh_invwt_valid)
        nh_invwt_fill();
#ifdef NH_MT2_CG
    if (nh_invgold != money_cnt(invent))
        fprintf(stderr, "BL_ORACLE cached %ld walked %ld\\n", nh_invgold, money_cnt(invent));
#endif
    return nh_invgold;
}

int
inv_weight()
{''')
p = R / 'src/hack.c'; t = p.read_text()
# inv_weight's own return type line precedes the original "inv_weight()" header: drop the duplicate created above
i = t.index('nh_invwt_fill()\n{'); head = t[:i]; j = head.rstrip('\n').rfind('\n'); ret = head[j + 1:].strip()
assert ret == 'int', repr(ret)
t = t[:j + 1] + 'static void\n' + t[i:]
p.write_text(t)
edit('include/extern.h', 'E int NDECL(inv_weight);', 'E int NDECL(inv_weight);\nE long NDECL(nh_money_invent);')
edit('win/rl/winrl.cc', 'blstats_[NLE_BL_GOLD] = money_cnt(invent);', 'blstats_[NLE_BL_GOLD] = nh_money_invent();')
edit('src/botl.c', 'money_cnt(invent)', 'nh_money_invent()', n=3)
edit('src/fountain.c', '''                        otmp->quan -= coin_loss;
''', '''                        otmp->quan -= coin_loss;
                        nh_invwt_dirty(); /* bl: coin quantity changed in place */
''')
print('bl applied')
