"""e6: the fast move's second set_apparxy() runs only when the believed hero position differs from the hero's. Exact: with
mux == u.ux && muy == u.uy every path of set_apparxy reaches found_you and stores the same two values; no draws, nothing else."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
old = '    set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */\n'
assert t.count(old) == 1
t = t.replace(old, '    if (mtmp->mux != u.ux || mtmp->muy != u.uy) /* e6: otherwise it would store the same position */\n        set_apparxy(mtmp); /* second call of the original: re-guesses for Invis/Displaced */\n')
p.write_text(t); print('e6 applied')
