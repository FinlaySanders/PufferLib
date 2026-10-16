"""win: the fast move's window masks from two two-lane extractions instead of four, and the squeeze/worm diagonal masks by bit
algebra. (1) struct nh_move_column keeps (nonrock, occupied) and (bad, door) adjacent, so one 8-byte load per column holds two
fields; bad = (special & ~door) | pile | trap | gas is kept by the five writers of those fields (nh_move_typ_set,
nh_pile_update, nh_trap_update, nh_gas_update_rect, nh_tile_clear_entities). (2) neighbours of a two-lane word = the two 32-bit
neighbours (rows <= 21 bits, lane 1 starts at bit 32, so the shifted guard bit is zero). (3) diagonal bit b is set when both of
its orthogonal neighbours are: the product form equals the per-bit form on all 512 windows. CG oracle BADCOL_ORACLE."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def patch(rel, pairs):
    p = s / rel; t = p.read_text()
    for old, new in pairs:
        assert t.count(old) == 1, (rel, t.count(old), old[:90]); t = t.replace(old, new)
    p.write_text(t)
patch('include/movement_masks.h', [
    ('struct nh_move_column { unsigned int nonrock, occupied, special, pile, trap, gas, obj, door, engr; };',
     'struct nh_move_column { unsigned int nonrock, occupied, bad, door, special, pile, trap, gas, obj, engr; }; /* win: pairs adjacent */'),
    ('''/* Bits follow the original x-major, then y-major traversal. */''',
     '''static inline void
nh_move_col_sync_bad(struct nh_move_column *c)
{
    c->bad = (c->special & ~c->door) | c->pile | c->trap | c->gas;
}

/* win: (nonrock, occupied) or (bad, door) of one column as one word, first field in the low lane */
static inline unsigned long long
nh_move_pair(const struct nh_move_column *c, int bad_door)
{
    unsigned long long w;
    __builtin_memcpy(&w, bad_door ? &c->bad : &c->nonrock, 8);
    return w;
}

/* Bits follow the original x-major, then y-major traversal. */'''),
    ('''static inline unsigned int
nh_move_valid(int x, int y)''', '''/* win: nh_move_neighbours() of both lanes at once */
static inline unsigned long long
nh_move_neighbours2(unsigned long long left, unsigned long long middle, unsigned long long right, int y)
{
    const unsigned long long k = 7ULL | (7ULL << 32);
    return ((((left << 1) >> y) & k) | ((((middle << 1) >> y) & k) << 3) | ((((right << 1) >> y) & k) << 6))
           & (0x1efULL | (0x1efULL << 32));
}

static inline unsigned int
nh_move_valid(int x, int y)'''),
])
patch('include/hack.h', [
    ('''    nh_move_set_col_bit(&level.move_columns[x + 1].door, y, typ == DOOR);
''', '''    nh_move_set_col_bit(&level.move_columns[x + 1].door, y, typ == DOOR);
    nh_move_col_sync_bad(&level.move_columns[x + 1]);
'''),
])
patch('src/mon.c', [
    ('''    nh_move_set_col_bit(&level.move_columns[x + 1].pile, y, f != 0);
''', '''    nh_move_set_col_bit(&level.move_columns[x + 1].pile, y, f != 0);
    nh_move_col_sync_bad(&level.move_columns[x + 1]);
'''),
    ('''    nh_move_set_col_bit(&level.move_columns[x + 1].trap, y, t != 0);
''', '''    nh_move_set_col_bit(&level.move_columns[x + 1].trap, y, t != 0);
    nh_move_col_sync_bad(&level.move_columns[x + 1]);
'''),
    ('''        if (domains & NH_MOVE_ENGR) level.move_columns[x].engr = 0;
    }''', '''        if (domains & NH_MOVE_ENGR) level.move_columns[x].engr = 0;
        nh_move_col_sync_bad(&level.move_columns[x]);
    }'''),
])
patch('src/region.c', [
    ('''        nh_move_set_col_bit(&level.move_columns[x + 1].gas, y, NH_SUMMARY(x, y).move_gas);
''', '''        nh_move_set_col_bit(&level.move_columns[x + 1].gas, y, NH_SUMMARY(x, y).move_gas);
        nh_move_col_sync_bad(&level.move_columns[x + 1]);
'''),
])
patch('src/monmove.c', [
    ('''        unsigned int dmask = nh_mt2_s7 ? ~0U : 0U;
        unsigned int bad = nh_move_neighbours((cols[0].special & ~(cols[0].door & dmask)) | cols[0].pile | cols[0].trap | cols[0].gas,
                                              (cols[1].special & ~(cols[1].door & dmask)) | cols[1].pile | cols[1].trap | cols[1].gas,
                                              (cols[2].special & ~(cols[2].door & dmask)) | cols[2].pile | cols[2].trap | cols[2].gas, omy);
        door_n = nh_move_neighbours(cols[0].door & dmask, cols[1].door & dmask, cols[2].door & dmask, omy);
''', '''        unsigned int dmask = nh_mt2_s7 ? ~0U : 0U, bad;
#ifdef NH_MT2_CG
        { int k; for (k = 0; k < 3; k++) if (cols[k].bad != ((cols[k].special & ~cols[k].door) | cols[k].pile | cols[k].trap | cols[k].gas))
            fprintf(stderr, "BADCOL_ORACLE column %d\\n", omx - 1 + k); }
#endif
        if (nh_mt2_s7) { /* win: bad and door in one extraction of the kept (bad, door) pairs */
            unsigned long long bd = nh_move_neighbours2(nh_move_pair(&cols[0], 1), nh_move_pair(&cols[1], 1), nh_move_pair(&cols[2], 1), omy);
            bad = (unsigned int) bd;
            door_n = (unsigned int) (bd >> 32);
        } else {
            bad = nh_move_neighbours(cols[0].special | cols[0].pile | cols[0].trap | cols[0].gas,
                                     cols[1].special | cols[1].pile | cols[1].trap | cols[1].gas,
                                     cols[2].special | cols[2].pile | cols[2].trap | cols[2].gas, omy);
            door_n = 0;
        }
'''),
    ('''        unsigned int nonrock_n = nh_move_neighbours(cols[0].nonrock, cols[1].nonrock, cols[2].nonrock, omy);
        unsigned int occ = nh_move_neighbours(cols[0].occupied, cols[1].occupied, cols[2].occupied, omy);
''', '''        unsigned long long nw = nh_move_neighbours2(nh_move_pair(&cols[0], 0), nh_move_pair(&cols[1], 0), nh_move_pair(&cols[2], 0), omy); /* win */
        unsigned int nonrock_n = (unsigned int) nw;
        unsigned int occ = (unsigned int) (nw >> 32);
'''),
    ('''            unsigned int r1 = !((nonrock_n >> 1) & 1U), r3 = !((nonrock_n >> 3) & 1U), r5 = !((nonrock_n >> 5) & 1U), r7 = !((nonrock_n >> 7) & 1U);
            unsigned int squeeze_n = (r1 & r3) | ((r1 & r5) << 2) | ((r7 & r3) << 6) | ((r7 & r5) << 8);
            unsigned int o1 = (occ >> 1) & 1U, o3 = (occ >> 3) & 1U, o5 = (occ >> 5) & 1U, o7 = (occ >> 7) & 1U;
            unsigned int worm_n = (o1 & o3) | ((o1 & o5) << 2) | ((o7 & o3) << 6) | ((o7 & o5) << 8);
''', '''            unsigned int R = ~nonrock_n & 0xAAU, O = occ & 0xAAU; /* win: a diagonal bit when both its orthogonal neighbours are set */
            unsigned int squeeze_n = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
            unsigned int worm_n = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
'''),
])
print('win applied')
