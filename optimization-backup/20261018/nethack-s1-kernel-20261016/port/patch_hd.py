"""hd: hidden monsters (mundetected, hides_under species: ceiling hiders and eels stay excluded by species) take the fast path.
The original turn reads mtmp->mundetected only in the hide-and-stay test and the post-move re-hide, both already replayed by the
fast path; movemon() tests it only for is_hider() species and eels."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
for old, new in (('NH_EW_ZERO(mtame); NH_EW_ZERO(m_ap_type); NH_EW_ZERO(mundetected); NH_EW_ZERO(mflee);', 'NH_EW_ZERO(mtame); NH_EW_ZERO(m_ap_type); NH_EW_ZERO(mflee); /* hd: mundetected free */'),
                 ('''        || m->mundetected || M_AP_TYPE(m) != M_AP_NOTHING || m->cham != NON_PM || m == u.ustuck)''',
                  '''        || M_AP_TYPE(m) != M_AP_NOTHING || m->cham != NON_PM || m == u.ustuck) /* hd: mundetected allowed */''')):
    assert t.count(old) == 1, old[:60]; t = t.replace(old, new)
p.write_text(t)
print('hd applied')
