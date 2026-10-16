"""to: nh_timeout()'s property loop skips four idle timers at a time. Exact: when none of the next four props has timeout bits,
the original iterations do nothing to them (and nothing runs between them that could set one); otherwise the first of the four
is processed as before and the scan resumes from the next prop, re-reading memory, so handler side effects are seen in order."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/timeout.c'; t = p.read_text()
old = '''    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++)
        if ((upp->intrinsic & TIMEOUT) && !(--upp->intrinsic & TIMEOUT)) {'''
assert t.count(old) == 1
t = t.replace(old, '''    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++)
        if (upp + 4 <= u.uprops + SIZE(u.uprops)
            && !((upp[0].intrinsic | upp[1].intrinsic | upp[2].intrinsic | upp[3].intrinsic) & TIMEOUT)) /* to: four idle timers */
            upp += 3;
        else if ((upp->intrinsic & TIMEOUT) && !(--upp->intrinsic & TIMEOUT)) {''')
p.write_text(t)
print('to applied')
