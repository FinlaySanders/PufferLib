"""em: cursor moves skip tgoto() (an sprintf of the escape sequence) when the tty emitter is off. xputs() drops the string in
that case (no tty_* observation bound and no ttyrec: every training env), so only the formatting is skipped; the cursor state
updates still run. tgotobuf is read only by the xputs() call that follows each tgoto()."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'win/tty/termcap.c'; t = p.read_text()
old = '''    xputs(tgoto(nh_CM, x, y));
    ttyDisplay->cury = y;'''
assert t.count(old) == 1
t = t.replace(old, '''    if (!ttyDisplay || ttyDisplay->nle_emit) /* em: xputs() drops the string otherwise */
        xputs(tgoto(nh_CM, x, y));
    ttyDisplay->cury = y;''')
p.write_text(t)
print('em applied')
