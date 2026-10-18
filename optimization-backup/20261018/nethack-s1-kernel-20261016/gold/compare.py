# before/after scoreboard from two score.json files (score.py <tag> lines writes them): phases, then branch sites matched by source text
import json, sys
K = '/puffertank/experiments/nethack-s1-kernel-20261016/gold'
A, B = (json.load(open(f'{K}/{t}/score.json')) for t in sys.argv[1:3]); top = int(sys.argv[3]) if len(sys.argv) > 3 else 30
def d(a, b): return f'{100 * (b / a - 1):+6.1f}%' if a else '   new'
print(f"{'phase':36s} {'instr/fast move':>22s} {'cycles %':>16s} {'misp/step':>18s} {'dsb/step':>18s}")
tot = {}
for ph in A['phases']:
    a, b = A['phases'][ph], B['phases'].get(ph, {})
    row = f'{ph:36s}'
    for ev in ('ins', 'cycles', 'misp', 'dsb'):
        x, y = a.get(ev, 0), b.get(ev, 0); tot.setdefault(ev, [0, 0]); tot[ev][0] += x; tot[ev][1] += y
        row += f' {x:7.1f} -> {y:7.1f}' + ('' if ev == 'cycles' else '')
    print(row)
print(f'{"monster subsystem":36s}' + ''.join(f' {tot[ev][0]:7.1f} -> {tot[ev][1]:7.1f}' for ev in ('ins', 'cycles', 'misp', 'dsb')))
for ev in ('cycles', 'misp', 'dsb', 'l1i'):
    if ev in A.get('step', {}) and ev in B.get('step', {}): print(f'  whole step {ev}: {A["step"][ev]:.0f} -> {B["step"][ev]:.0f} {d(A["step"][ev], B["step"][ev])}')
if 'precise_total' in A and 'precise_total' in B:
    print(f'PRECISE mispredicts per step {A["precise_total"]:.0f} -> {B["precise_total"]:.0f} {d(A["precise_total"], B["precise_total"])}')
    for ph in sorted(set(A['precise_phase']) | set(B['precise_phase']), key=lambda p: -A['precise_phase'].get(p, 0)):
        if ph == 'None': continue
        print(f'  {ph:36s} {A["precise_phase"].get(ph, 0):7.1f} -> {B["precise_phase"].get(ph, 0):7.1f}')
    keys = sorted(set(A['sites']) | set(B['sites']), key=lambda k: -max(A['sites'].get(k, {}).get('misp', 0), B['sites'].get(k, {}).get('misp', 0)))
    print('branch sites (by source text; misp per step before -> after):')
    for k in keys[:top]:
        a, b = A['sites'].get(k), B['sites'].get(k)
        loc = (b or a)['loc']; ph = (b or a)['ph']; txt = k.split('|', 1)[1] if '|' in k else ''
        print(f'  {a["misp"] if a else 0:6.1f} -> {b["misp"] if b else 0:6.1f}  {ph[:17]:17s} {loc:24s} {txt[:100]}')
