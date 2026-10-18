"""lg: the leprechaun tests' findgold(invent) (a full hero-inventory walk when the hero carries no gold) read bl's cached
first-coin quantity: COIN_CLASS holds only GOLD_PIECE, and a coin stack in invent has quan > 0. CG builds keep BL_ORACLE."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = '(mdat->mlet == S_LEPRECHAUN && !findgold(invent)'
assert t.count(a) == 2
t = t.replace(a, '(mdat->mlet == S_LEPRECHAUN && !nh_money_invent() /* lg */')
b = '((ygold = findgold(invent)) ? ygold->quan : 0L)'
assert t.count(b) == 2
t = t.replace(b, '(ygold = 0, nh_money_invent()) /* lg */')
p.write_text(t)
print('lg applied')
