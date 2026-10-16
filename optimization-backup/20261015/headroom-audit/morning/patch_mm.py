"""mm: movemon()'s per-monster Conflict test reads the cached hero-state word when it is valid: hero_valid && !hero_bad implies
!Conflict (hero_bad includes Conflict, and the word is invalidated wherever the fast path's hero properties can change)."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/mon.c'; t = p.read_text()
old = '''        if (Conflict && !mtmp->iswiz && mtmp->mcansee) {'''
assert t.count(old) == 1
t = t.replace(old, '''        if (!(nh_mt2_hero_valid && !nh_mt2_hero_bad) && Conflict && !mtmp->iswiz && mtmp->mcansee) { /* mm */''')
p.write_text(t)
print('mm applied')
