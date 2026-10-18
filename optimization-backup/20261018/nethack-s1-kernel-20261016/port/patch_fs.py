"""fs: flush_screen() walks a per-row bitmask of changed cells (kept beside the changed plane by every writer: show_glyph,
newsym_force, clear_glyph_buffer) inside each row's [gbuf_start, gbuf_stop] range, in ascending x as before, instead of
testing every cell of the range. CG builds check bits == changed bytes at every flush (FS_ORACLE)."""
import sys
from pathlib import Path
R = Path(sys.argv[1])
def edit(f, old, new, n=1):
    p = R / f; t = p.read_text(); assert t.count(old) == n, (f, old[:70], t.count(old)); p.write_text(t.replace(old, new))
F = 'src/display.c'
edit(F, '''    xchar changed[ROWNO][COLNO];
} gbuf_state;''', '''    xchar changed[ROWNO][COLNO];
    unsigned long long cbits[ROWNO][2]; /* fs: bit x of row y == (changed[y][x] != 0) */
} gbuf_state;''')
edit(F, '#define gbuf_changed (((gbuf_state *) nle_gbuf_blob())->changed)',
     '#define gbuf_changed (((gbuf_state *) nle_gbuf_blob())->changed)\n#define gbuf_cbits (((gbuf_state *) nle_gbuf_blob())->cbits)')
edit(F, '''    newsym(x,y);
    gbuf_changed[y][x] = 1;
''', '''    newsym(x,y);
    gbuf_changed[y][x] = 1;
    gbuf_cbits[y][x >> 6] |= 1ULL << (x & 63); /* fs */
''')
edit(F, '''        gbuf_glyph[y][x] = glyph;
        gbuf_changed[y][x] = 1;
''', '''        gbuf_glyph[y][x] = glyph;
        gbuf_changed[y][x] = 1;
        gbuf_cbits[y][x >> 6] |= 1ULL << (x & 63); /* fs */
''')
edit(F, '''            gbuf_changed[y][x] = (xchar) nh_cur->g_display_c_nul_gbuf_new;
        }
    }
''', '''            gbuf_changed[y][x] = (xchar) nh_cur->g_display_c_nul_gbuf_new;
        }
        gbuf_cbits[y][0] = (xchar) nh_cur->g_display_c_nul_gbuf_new ? ~0ULL : 0ULL; /* fs */
        gbuf_cbits[y][1] = (xchar) nh_cur->g_display_c_nul_gbuf_new ? (1ULL << (COLNO - 64)) - 1ULL : 0ULL;
    }
''')
edit(F, '''    for (y = 0; y < ROWNO; y++) {
        for (x = gbuf_start[y]; x <= gbuf_stop[y]; x++)
            if (gbuf_changed[y][x]) {
                print_glyph(WIN_MAP, x, y, gbuf_glyph[y][x], get_bk_glyph(x, y));
                gbuf_changed[y][x] = 0;
            }
    }
''', '''#ifdef NH_MT2_CG
    for (y = 0; y < ROWNO; y++)
        for (x = 0; x < COLNO; x++)
            if ((gbuf_changed[y][x] != 0) != (int) ((gbuf_cbits[y][x >> 6] >> (x & 63)) & 1ULL))
                fprintf(stderr, "FS_ORACLE %d,%d changed %d\\n", x, y, gbuf_changed[y][x]);
#endif
    for (y = 0; y < ROWNO; y++) { /* fs: set bits of the row's changed range, ascending x */
        int s = gbuf_start[y], e = gbuf_stop[y], w;
        for (w = s >> 6; s <= e && w <= (e >> 6); w++) {
            int lo = w << 6, a = s > lo ? s - lo : 0, b = e < lo + 63 ? e - lo : 63;
            unsigned long long m = gbuf_cbits[y][w] & (~0ULL << a) & (b == 63 ? ~0ULL : (1ULL << (b + 1)) - 1ULL);
            while (m) {
                x = lo + __builtin_ctzll(m);
                m &= m - 1;
                print_glyph(WIN_MAP, x, y, gbuf_glyph[y][x], get_bk_glyph(x, y));
                gbuf_changed[y][x] = 0;
                gbuf_cbits[y][w] &= ~(1ULL << (x - lo));
            }
        }
    }
''')
print('fs applied')
