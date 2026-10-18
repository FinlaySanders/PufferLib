"""gs: getobj() without per-item string compares and without qsort. The item loop tested the action word with up to ~20
strcmp() calls per inventory item (taking_off(), putting_on() and the "ugly checks"); word is constant for the call and strcmp
is pure, so each test is computed once before the loop, keeping every short-circuit chain's order. The invlet sort that feeds
the loop (sortloot(SORTLOOT_INVLET) with no filter) orders by invlet rank, ties by original index: a total order, so a stable
insertion sort on the same key yields the same array (the inventory is nearly sorted already)."""
import sys, re
from pathlib import Path
p = Path(sys.argv[1]) / 'src/invent.c'; t = p.read_text()
def rep(old, new, cnt=1):
    global t
    assert t.count(old) == cnt, (t.count(old), old[:70]); t = t.replace(old, new)
rep('''struct obj *
getobj(let, word)''', '''/* gs: sortloot(olist, SORTLOOT_INVLET, FALSE, NULL) without qsort: same key (invlet rank), ties by original index */
static int
nh_invlet_rank(int c)
{
    return ('a' <= c && c <= 'z') ? (c - 'a' + 2) : ('A' <= c && c <= 'Z') ? (c - 'A' + 2 + 26)
           : (c == '$') ? 1 : (c == '#') ? 1 + 52 + 1 : 1 + 52 + 1 + 1;
}
static Loot *
nh_sortloot_invlet(struct obj **olist)
{
    Loot *sli, tmp;
    struct obj *o;
    unsigned n = 0, i, j;
    int k;

    for (o = *olist; o; o = o->nobj)
        ++n;
    sli = (Loot *) alloc((n + 1) * sizeof *sli);
    for (i = 0, o = *olist; o; o = o->nobj, ++i) {
        sli[i].obj = o, sli[i].indx = (int) i;
        sli[i].str = (char *) 0;
        sli[i].orderclass = sli[i].subclass = sli[i].disco = 0;
    }
    for (i = 1; i < n; i++) {
        tmp = sli[i];
        k = nh_invlet_rank(tmp.obj->invlet);
        for (j = i; j > 0 && nh_invlet_rank(sli[j - 1].obj->invlet) > k; j--)
            sli[j] = sli[j - 1];
        sli[j] = tmp;
    }
    sli[n].obj = (struct obj *) 0, sli[n].indx = -1;
    sli[n].str = (char *) 0;
    sli[n].orderclass = sli[n].subclass = sli[n].disco = 0;
    return sli;
}

struct obj *
getobj(let, word)''')
rep('''    sortedinvent = sortloot(&invent, SORTLOOT_INVLET, FALSE,
                            (boolean FDECL((*), (OBJ_P))) 0);
''', '''    sortedinvent = nh_sortloot_invlet(&invent); /* gs */
''')
a = t.index('    for (srtinv = sortedinvent; (otmp = srtinv->obj) != 0; ++srtinv) {')
b = t.index('    unsortloot(&sortedinvent);', a)
seg = t[a:b]
words = sorted(set(re.findall(r'!strcmp\(word, "([^"]+)"\)', seg)))
def flag(w): return 'gw_' + re.sub(r'[^a-z]', '_', w)
for w in words:
    seg = seg.replace(f'!strcmp(word, "{w}")', flag(w))
seg = seg.replace('taking_off(word)', 'gw_takeoff').replace('putting_on(word)', 'gw_puton')
seg = seg.replace('!strncmp(word, "rub on the stone", 16)', 'gw_rubstone')
assert 'strcmp(word' not in seg and 'strncmp(word' not in seg, 'unconverted test'
decl = '    { /* gs: the action word tests, once per call */\n'
decl += '    boolean gw_takeoff = taking_off(word), gw_puton = putting_on(word), gw_rubstone = !strncmp(word, "rub on the stone", 16);\n'
for w in words:
    decl += f'    boolean {flag(w)} = !strcmp(word, "{w}");\n'
t = t[:a] + decl + seg + '    }\n' + t[b:]
p.write_text(t)
print('gs applied:', len(words), 'word tests hoisted')
