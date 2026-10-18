"""tm: nh_timeout()'s property loop acts only on an intrinsic with TIMEOUT bits set; one OR over the intrinsic words decides
whether any has them before walking the loop."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/timeout.c'; t = p.read_text()
old = '''    was_flying = Flying;
    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++)
        if ((upp->intrinsic & TIMEOUT) && !(--upp->intrinsic & TIMEOUT)) {'''
assert t.count(old) == 1
t = t.replace(old, '''    was_flying = Flying;
    long tm_any = 0;
    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++) /* tm */
        tm_any |= upp->intrinsic;
    if (tm_any & TIMEOUT)
    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++)
        if ((upp->intrinsic & TIMEOUT) && !(--upp->intrinsic & TIMEOUT)) {''')
p.write_text(t)
print('tm applied')
