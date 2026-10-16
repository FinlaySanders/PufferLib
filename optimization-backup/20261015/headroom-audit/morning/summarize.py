# morning queue summary: exactness/oracles, per-item P/E A/B against the morning base, combination, box, pool, regime
import re, collections, os, statistics as st
M = '/puffertank/experiments/nethack-headroom-20261015/morning'
ab = open(f'{M}/AB.txt').read().split('\n') if os.path.exists(f'{M}/AB.txt') else []
log = open(f'{M}/LOG.txt').read().split('\n')
def sps(l):
    m = re.search(r'sps=([\d.]+)', l); return float(m.group(1)) if m else None
print('# Morning results (generated)\n')
print('## Exactness (CG oracles, gates, corpus, 8-game hash)\n')
[print('- ' + l) for l in log if ' ORACLE ' in l or ' EXACT ' in l or 'FAILED' in l or 'NOT EXACT' in l]
print('\n## Items vs the morning base PGO (rot16, 128 games; P-core cpu2 x3, E-core cpu16 x2)\n')
print('| item | P base | P item | P gain | E base | E item | E gain | hashes |\n|---|---:|---:|---:|---:|---:|---:|---|')
R = collections.defaultdict(list); H = collections.defaultdict(set)
for l in ab:
    m = re.match(r'AB (\S+) cpu(\d+) rep\d+', l)
    if m and sps(l): R[(m.group(1), m.group(2))].append(sps(l)); H[m.group(1)].update(re.findall(r'obs=(\S+)', l))
names = [n for n in dict.fromkeys(re.match(r'AB (\S+)', l).group(1) for l in ab if l.startswith('AB ')) if not n.startswith('base_for_')]
for n in names:
    row = []
    for c in ('2', '16'):
        b, e = R.get((f'base_for_{n}', c), []), R.get((n, c), [])
        row += [f'{st.mean(b):,.0f}', f'{st.mean(e):,.0f}', f'{100*(st.mean(e)/st.mean(b)-1):+.2f}%'] if b and e else ['-'] * 3
    print(f'| {n} | ' + ' | '.join(row) + f' | {",".join(sorted(H[n]))} |')
for tag, title in (('BOX', 'Whole box, hybrid harness, 24 workers, zero latency'), ('POOL', 'Trainer pool harness, 24 workers'), ('REGIME', 'Game-age regimes, P-core')):
    rows = [l for l in ab if l.startswith(tag + ' ')]
    if not rows: continue
    print(f'\n## {title}\n')
    g = collections.defaultdict(list)
    for l in rows:
        k = ' '.join(w for w in l.split()[1:] if not w.startswith(('rep', 'sps=', 'obs=')))
        if sps(l): g[k].append(sps(l))
    for k, v in g.items(): print(f'- {k}: mean {st.mean(v):,.0f} (n={len(v)}: {", ".join(f"{x:,.0f}" for x in v)})')
print('\n## Log\n'); [print('    ' + l) for l in log if l]
