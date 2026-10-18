"""ds2 (replaces ds): dosearch0() returns at once when its loop would neither draw nor change anything. With aflag (intrinsic
autosearch) the loop acts only on secret doors, secret corridors and traps next to the hero; an explicit search also feels
squares when blind, looks for monsters (mfind0) and clears invisible markers (unmap_invisible), so it needs in addition: not
blind, no monster and no invisible-marker glyph on the eight squares. Traps and monsters come from the column bitmaps t_at()
and the window already trust (written together with level.monsters / the trap list); the hero's square is excluded as in the
loop; the map edge keeps the loop."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/detect.c'; t = p.read_text()
old = '''        if (fund > 5)
            fund = 5;
        for (x = u.ux - 1; x < u.ux + 2; x++)'''
assert t.count(old) == 1
t = t.replace(old, '''        if (fund > 5)
            fund = 5;
        if (u.ux > 1 && u.ux < COLNO - 2 && u.uy > 0 && u.uy < ROWNO - 1 && (aflag || !Blind)) { /* ds2 */
            int hx = u.ux, hy = u.uy, dx, dy, act = 0;
            for (dx = -1; dx <= 1; dx++) {
                unsigned int keep = dx ? 7U : 5U; /* not the hero's own square */
                act |= ((level.move_columns[hx + dx + 1].trap >> (hy - 1)) & keep) != 0;
                if (!aflag)
                    act |= ((level.move_columns[hx + dx + 1].occupied >> (hy - 1)) & keep) != 0;
                for (dy = -1; dy <= 1; dy++) {
                    int typ = NH_TILE(hx + dx, hy + dy).typ;
                    act |= ((typ == SDOOR) | (typ == SCORR)
                            | (!aflag & glyph_is_invisible(NH_TILE(hx + dx, hy + dy).glyph))) & ((dx | dy) != 0);
                }
            }
            if (!act)
                return 1;
        }
        for (x = u.ux - 1; x < u.ux + 2; x++)''')
p.write_text(t)
print('ds2 applied')
