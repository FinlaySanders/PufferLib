"""ds: dosearch0() returns before its neighbour loop when that loop can have no effect: no hidden door or corridor and no trap
among the eight neighbours (column masks; new 'hid' column field = SDOOR|SCORR kept by nh_move_typ_set), and for an explicit
search: not blind, no monster, no remembered-invisible marker. Each skipped statement is then a no-op: feel_location needs
Blind && !aflag, the rnl() draws need a hidden cell or an unseen trap, mfind0 needs a monster, unmap_invisible needs the marker.
CG oracle SEARCH_ORACLE re-checks every skipped loop with the original accessors."""
import re, sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'include/movement_masks.h'; t = p.read_text()
assert t.count('engr; };') == 1
t = t.replace('engr; };', 'engr, hid; };')
p.write_text(t)
p = s / 'include/hack.h'; t = p.read_text()
old = '    nh_move_set_col_bit(&level.move_columns[x + 1].door, y, typ == DOOR);\n'
assert t.count(old) == 1
t = t.replace(old, old + '    nh_move_set_col_bit(&level.move_columns[x + 1].hid, y, typ == SDOOR || typ == SCORR); /* ds */\n')
p.write_text(t)
p = s / 'src/detect.c'; t = p.read_text()
old = '''#ifdef NH_MT2_CG
NH_CYC_WRAP(int, dosearch0, (int), (int aflag), dosearch0_impl(aflag), nh_cyc_dosearch)
#endif'''
assert t.count(old) == 1
t = t.replace(old, '''/* ds: TRUE when dosearch0()'s neighbour loop can have no effect */
static boolean
nh_search_inert(int aflag)
{
    int x = u.ux, y = u.uy, dx, dy;
    const struct nh_move_column *c = &level.move_columns[x];
    unsigned int any = nh_move_neighbours(c[0].hid | c[0].trap, c[1].hid | c[1].trap, c[2].hid | c[2].trap, y);

    if (!aflag) {
        if (Blind)
            return FALSE;
        any |= nh_move_neighbours(c[0].occupied, c[1].occupied, c[2].occupied, y);
        if (!any)
            for (dx = -1; dx <= 1; dx++)
                for (dy = -1; dy <= 1; dy++)
                    if ((dx || dy) && isok(x + dx, y + dy) && glyph_is_invisible(NH_TILE(x + dx, y + dy).glyph))
                        return FALSE;
    }
#ifdef NH_MT2_CG
    if (!any) {
        extern struct trap *nh_trap_walk_ext(int, int);
        for (dx = -1; dx <= 1; dx++)
            for (dy = -1; dy <= 1; dy++) {
                int xx = x + dx, yy = y + dy, ty;
                struct trap *tr;
                if (!(dx || dy) || !isok(xx, yy)) continue;
                ty = NH_TILE(xx, yy).typ;
                tr = nh_trap_walk_ext(xx, yy);
                if (ty == SDOOR || ty == SCORR || (tr && !tr->tseen) || (!aflag && (m_at(xx, yy) || Blind || glyph_is_invisible(NH_TILE(xx, yy).glyph))))
                    fprintf(stderr, "SEARCH_ORACLE %d,%d aflag %d\\n", xx, yy, aflag);
            }
    }
#endif
    return !any;
}

#ifdef NH_MT2_CG
NH_CYC_WRAP(int, dosearch0, (int), (int aflag), dosearch0_impl(aflag), nh_cyc_dosearch)
#endif''')
old = '''        if (fund > 5)
            fund = 5;
        for (x = u.ux - 1; x < u.ux + 2; x++)'''
assert t.count(old) == 1
t = t.replace(old, '''        if (fund > 5)
            fund = 5;
        if (nh_search_inert(aflag)) /* ds */
            return 1;
        for (x = u.ux - 1; x < u.ux + 2; x++)''')
p.write_text(t)
print('ds applied')
