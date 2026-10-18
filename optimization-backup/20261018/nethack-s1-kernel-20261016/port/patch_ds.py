"""ds: intrinsic autosearch (dosearch0(1), every turn for searching heroes) returns at once when no neighbour of the hero is a
secret door, a secret corridor or a trap: with aflag set the original loop acts only on those three (the monster, invisible
marker and blind-feel steps all require !aflag), so it would change nothing and draw nothing. Traps come from the column
bitmaps t_at() itself trusts; the hero's own square is excluded as in the loop; the map edge keeps the loop."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/detect.c'; t = p.read_text()
old = '''        if (fund > 5)
            fund = 5;
        for (x = u.ux - 1; x < u.ux + 2; x++)'''
assert t.count(old) == 1
t = t.replace(old, '''        if (fund > 5)
            fund = 5;
        if (aflag && u.ux > 1 && u.ux < COLNO - 2 && u.uy > 0 && u.uy < ROWNO - 1) { /* ds */
            int hx = u.ux, hy = u.uy, dx, dy, hidden = 0;
            unsigned int traps = 0;
            for (dx = -1; dx <= 1; dx++) {
                traps |= ((level.move_columns[hx + dx + 1].trap >> (hy - 1)) & 7U) & (dx ? 7U : 5U);
                for (dy = -1; dy <= 1; dy++) {
                    int typ = NH_TILE(hx + dx, hy + dy).typ;
                    hidden |= ((typ == SDOOR) | (typ == SCORR)) & ((dx | dy) != 0);
                }
            }
            if (!hidden && !traps)
                return 1;
        }
        for (x = u.ux - 1; x < u.ux + 2; x++)''')
p.write_text(t)
print('ds applied')
