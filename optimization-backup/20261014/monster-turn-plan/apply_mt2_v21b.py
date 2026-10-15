"""v2.1b: the per-cell object categories read corpsenm, which two writers change on objects already on the floor (mkcorpstat overrides
mksobj_at's random type after placement; set_corpsenm can run on floor objects): refresh the cell summary there (NH_PILE_WRITE)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
p = src / 'src/mkobj.c'; t = p.read_text()
for old, new in (('    obj->corpsenm = id;\n', '    NH_PILE_WRITE(obj, (obj->corpsenm = id)); /* v2.1b: floor object categories read corpsenm */\n'),
                 ('        otmp->corpsenm = monsndx(ptr);\n', '        NH_PILE_WRITE(otmp, (otmp->corpsenm = monsndx(ptr))); /* v2.1b: placed by mksobj_at before this override */\n')):
    assert t.count(old) == 1, old; t = t.replace(old, new)
p.write_text(t); print('v2.1b applied')
