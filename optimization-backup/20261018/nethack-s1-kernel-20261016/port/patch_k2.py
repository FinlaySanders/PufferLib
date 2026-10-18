"""k2 (kernel round 2, entry + search): (1) before the move point m_move_fast's species tests read spw (nh_spw[mnum], loaded at
entry) instead of recomputing the species index from ptr; ptr == mtmp->data until mintrap() after the move. (2) the search box
scan tests each column's any-object mask first (written together with the category bytes by nh_pile_update) and loads the
category bytes only for columns holding an object in the row range."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index(' postmov:', a)
seg = t[a:b]
n = seg.count('SPWQ(ptr, ')
seg = seg.replace('SPWQ(ptr, SPW_MERC, is_mercenary(ptr))', '((spw & SPW_MERC) != 0)')
seg = seg.replace('SPWQ(ptr, SPW_SWIMMER, is_swimmer(ptr))', '((spw & SPW_SWIMMER) != 0)')
seg = seg.replace('SPWQ(ptr, SPW_LIKELAVA, likes_lava(ptr))', '((spw & SPW_LIKELAVA) != 0)')
seg = seg.replace('SPWQ(ptr, SPW_THROWSROCKS, throws_rocks(ptr))', '((spw & SPW_THROWSROCKS) != 0)')
seg = seg.replace('SPWQ(ptr, SPW_UNICORN, is_unicorn(ptr))', '((spw & SPW_UNICORN) != 0)')
assert seg.count('SPWQ(ptr, ') == 0 and n == 9, n
t = t[:a] + seg + t[b:]
old = '''    for (x = lx; x <= hx; x++) { /* v2.3a: cells whose category byte meets mm, one compare per column, no per-cell branch */
        __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *) &nh_move_objcat[x][ly]), vm);
        unsigned int b = (~(unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi8(v, z))) & rmask;
        cb[x - lx] = b;
        cols |= (unsigned int) (b != 0) << (x - lx);
    }'''
assert t.count(old) == 1
t = t.replace(old, '''    {
        unsigned int occ = 0; /* k2: columns holding any object in the row range */
        for (x = lx; x <= hx; x++)
            occ |= (unsigned int) (((level.move_columns[x + 1].obj >> ly) & rmask) != 0) << (x - lx);
        while (occ) {
            unsigned int b;
            c = __builtin_ctz(occ);
            occ &= occ - 1;
            x = lx + c;
            {
                __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *) &nh_move_objcat[x][ly]), vm);
                b = (~(unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi8(v, z))) & rmask;
            }
            cb[c] = b;
            cols |= (unsigned int) (b != 0) << c;
        }
    }''')
old = '''                if (c != nh_move_objcat[bx][by]) fprintf(stderr, "OBJCAT_MISMATCH %d,%d stored %u computed %u\\n", bx, by, nh_move_objcat[bx][by], c); } }'''
assert t.count(old) == 1, t.count(old)
t = t.replace(old, '''                if (c != nh_move_objcat[bx][by]) fprintf(stderr, "OBJCAT_MISMATCH %d,%d stored %u computed %u\\n", bx, by, nh_move_objcat[bx][by], c);
                if ((((level.move_columns[bx + 1].obj >> by) & 1U) != 0) != (level.objs[bx][by] != 0)) fprintf(stderr, "OBJCOL_ORACLE %d,%d\\n", bx, by); } }''')
p.write_text(t)
print('k2 applied')
