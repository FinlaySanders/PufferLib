"""ni: dochug() kept out of line. Its body is the slow path for every monster the fast path refuses; inlined into the movemon
loop it spreads the hot loop over far more code (mb2, where an edit made the compiler stop inlining it, ran +1.2% on P)."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
old = 'int\ndochug(mtmp)\nregister struct monst *mtmp;\n{'
assert t.count(old) == 1
p.write_text(t.replace(old, 'int __attribute__((noinline)) /* ni */\ndochug(mtmp)\nregister struct monst *mtmp;\n{'))
print('ni applied')
