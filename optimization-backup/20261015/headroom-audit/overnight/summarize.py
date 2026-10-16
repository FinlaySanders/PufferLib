# morning summary of the overnight queue: exactness, P/E-core A/B per experiment, packer, rotation, scaling, whole-box scoreboard
import re, collections, statistics as st
O = '/puffertank/experiments/nethack-headroom-20261015/overnight'
ab = open(f'{O}/AB.txt').read().split('\n') if __import__('os').path.exists(f'{O}/AB.txt') else []
log = open(f'{O}/LOG.txt').read().split('\n')
def sps(l):
    m = re.search(r'sps=([\d.]+)', l); return float(m.group(1)) if m else None
print('# Overnight results (generated)\n')
print('## Exactness and builds\n'); [print('- ' + l) for l in log if ' B ' in l and ('exactness' in l or 'FAILED' in l or 'NOT EXACT' in l)]
print('\n## Experiments vs the v2.3f PGO base (rot16, 128 games)\n')
print('| experiment | P-core base | P-core exp | P gain | E-core base | E-core exp | E gain | obs hashes |\n|---|---:|---:|---:|---:|---:|---:|---|')
R = collections.defaultdict(list); H = collections.defaultdict(set)
for l in ab:
    m = re.match(r'AB (\S+) cpu(\d+) rep\d+', l)
    if m and sps(l): R[(m.group(1), m.group(2))].append(sps(l)); H[m.group(1)].update(re.findall(r'obs=(\S+)', l))
names = sorted({k[0] for k in R if not k[0].startswith('base_for_')}, key=lambda n: min(i for i, l in enumerate(ab) if f'AB {n} ' in l))
for n in names:
    row = []
    for c in ('2', '16'):
        b, e = R.get((f'base_for_{n}', c), []), R.get((n, c), [])
        if b and e: row += [f'{st.mean(b):,.0f}', f'{st.mean(e):,.0f}', f'{100*(st.mean(e)/st.mean(b)-1):+.2f}%']
        else: row += ['-', '-', '-']
    print(f'| {n} | ' + ' | '.join(row) + f' | {",".join(sorted(H[n]))} |')
pk = collections.defaultdict(list)
for l in ab:
    m = re.match(r'PK (\w) rep', l)
    if m and sps(l): pk[m.group(1)].append(sps(l))
if pk.get('A') and pk.get('C'):
    print(f'\n## Packer PA+PC (harness header): A {st.mean(pk["A"]):,.0f} vs C {st.mean(pk["C"]):,.0f} = {100*(st.mean(pk["C"])/st.mean(pk["A"])-1):+.2f}%  (reps A {pk["A"]}, C {pk["C"]})')
print('\n## Rotation sweep (games in the active set per core; base engine, P-core)\n')
for l in ab:
    if l.startswith('ROT'): print('- ' + l)
print('\n## Whole-box scaling by core set (hybrid harness, zero latency)\n')
for l in ab:
    if l.startswith('SCALE'): print('- ' + l)
print('\n## Whole-box scoreboard (24 workers, zero latency, 4 reps)\n')
bx = collections.defaultdict(list)
for l in ab:
    m = re.match(r'BOX (\S+) rep', l)
    if m and sps(l): bx[m.group(1)].append(sps(l))
for e, v in bx.items(): print(f'- {e}: mean {st.mean(v):,.0f} (reps {", ".join(f"{x:,.0f}" for x in v)})' + (f', {100*(st.mean(v)/st.mean(bx["base"])-1):+.2f}% vs base' if 'base' in bx and e != 'base' else ''))
print('\n## Log\n'); [print('    ' + l) for l in log if l]
