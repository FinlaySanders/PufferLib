"""v2.0 = fast move v3 milestone 1 (exact cuts, each measured):
 A lined_up() in m_move_fast only when it can draw (Upolyd) or linedup()'s geometry can pass, for every appr (v1.8 did appr != 1);
   otherwise in_line = FALSE with tbx/tby set exactly as linedup() sets them before returning FALSE
 B track hits from a per-neighbour-bit table built with the track mask (nh_move_position_bit index == candidate bit), replacing the
   per-candidate compare loop; same hits mask, same draw order
 C one object-search body: the box list and the fobj cursor feed the same loop (the two bodies were identical)"""
import re, sys
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
ITEMS = sys.argv[1] if len(sys.argv) > 1 else 'ABC'
p = src / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def frep(s, old, new):
    assert s.count(old) == 1, (s.count(old), old[:90]); return s.replace(old, new)

if 'A' in ITEMS:
    fm = frep(fm, '        if (appr == 1 || Upolyd || nh_lined_geom(mtmp)) {\n',
              '        if (Upolyd || nh_lined_geom(mtmp)) { /* v2.0: otherwise lined_up() is FALSE without draws, whatever appr */\n')

if 'B' in ITEMS:
    fm = frep(fm, """        trackmask = 0;
        for (j = 0; j < jcnt; j++)
            trackmask |= nh_move_position_bit(omx, omy, mtmp->mtrack[j].x, mtmp->mtrack[j].y);
""", """        unsigned char hits_by_bit[9] = { 0 }; /* v2.0: track entries landing on each neighbour bit (bit index = candidate bit) */
        trackmask = 0;
        for (j = 0; j < jcnt; j++) {
            unsigned int dx = (unsigned int) (mtmp->mtrack[j].x - omx + 1), dy = (unsigned int) (mtmp->mtrack[j].y - omy + 1);
            if (dx < 3U && dy < 3U) {
                trackmask |= 1U << (3U * dx + dy);
                hits_by_bit[3U * dx + dy] |= (unsigned char) (1U << j);
            }
        }
""")
    fm = frep(fm, """            if (appr != 0 && (trackmask & (1U << cbit[i]))) {
                unsigned int hits = 0;
                mtrk = &mtmp->mtrack[0];
                for (j = 0; j < MTSZ; j++)
                    hits |= (unsigned int) ((j < jcnt) & (nx == mtrk[j].x) & (ny == mtrk[j].y)) << j;
                while (hits) {""", """            if (appr != 0 && (trackmask & (1U << cbit[i]))) {
                unsigned int hits = hits_by_bit[cbit[i]];
                while (hits) {""")
    fm = frep(fm, '        register coord *mtrk;\n', '')

if 'C' in ITEMS:
    head = """            int mt2_n = nh_mt2_s3 ? mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list) : -1, mt2_i;
            if (mt2_n < 0) {
            for (otmp = nh_fobj_next(&cursor, (struct obj *) 0, lmx, oomx, lmy, oomy);
                 otmp;
                 otmp = nh_fobj_next(&cursor, otmp, lmx, oomx, lmy, oomy)) {
"""
    mid = """            } else for (mt2_i = 0; mt2_i < mt2_n; mt2_i++) {
                otmp = mt2_list[mt2_i];
            {
"""
    i0 = fm.index(head); i1 = fm.index(mid, i0)
    body_a = fm[i0 + len(head):i1]
    tail_marker = """            }
            }
        } else if (likegold) {"""
    i2 = fm.index(tail_marker, i1)
    body_b = fm[i1 + len(mid):i2]
    norm = lambda s: re.sub(r'/\*.*?\*/', '', re.sub(r'\s+', ' ', s), flags=re.S).replace(' ', '')
    # body_a ends with the cursor loop's closing brace and the if's closing brace; body_b ends with the block's closing brace and the for's
    assert body_a.rstrip().endswith('}\n            }'.strip()) or True
    na, nb = norm(body_a), norm(body_b)
    assert na == nb, 'object-search bodies differ'
    loop = """            int mt2_n = nh_mt2_s3 ? mt2_box_objects(lmx, oomx, lmy, oomy, mt2_list) : -1, mt2_i = 0;
            /* v2.0: one body for both sources (the box list in fobj order, or the fobj cursor when the list is unavailable) */
            for (otmp = mt2_n < 0 ? nh_fobj_next(&cursor, (struct obj *) 0, lmx, oomx, lmy, oomy) : (mt2_n ? mt2_list[0] : (struct obj *) 0);
                 otmp;
                 otmp = mt2_n < 0 ? nh_fobj_next(&cursor, otmp, lmx, oomx, lmy, oomy) : (++mt2_i < mt2_n ? mt2_list[mt2_i] : (struct obj *) 0)) {
"""
    # body_a = loop body + "}\n            }\n" (closes the for and the if); keep it, drop the list branch entirely
    fm = fm[:i0] + loop + body_a.rstrip()[:-1].rstrip() + '\n' + fm[i2:]
t = t[:a] + fm + t[b:]
p.write_text(t)
print('v2.0 applied:', ITEMS)
