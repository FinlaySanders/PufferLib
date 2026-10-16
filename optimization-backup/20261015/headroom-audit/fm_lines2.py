# per-phase and per-line attribution of fast-move samples (cycles, mispredicts, DSB misses, L1i misses) from perf scripts of the
# debug-info PGO twin; addresses -> source lines with addr2line -i (innermost frame + the monmove.c frame that contains it)
import collections, os, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
LIB = os.environ.get('LIB', '/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo_g/build/libnethack.so')
SYMS = ('m_move_fast.lto_priv.0', 'm_move_fast.lto_priv.0.cold')
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3 and p[2] in SYMS: nm[p[2]] = int(p[0], 16)
samples = collections.defaultdict(collections.Counter); totals = collections.Counter()
import os
FILES = sys.argv[1:] if len(sys.argv) > 1 else ['fmg_rec2', 'fmg_rec2_fe']
for f in FILES:
    for l in open(f'{A}/{f}.script.txt', errors='replace'):
        m = re.search(r'(cpu_core/)?([a-z0-9_.]+)/?[a-z]*:\s+[0-9a-f]+\s+(\S+)\+0x([0-9a-f]+)', l)
        if not m: continue
        ev, sym, off = m.group(2), m.group(3), int(m.group(4), 16)
        totals[ev] += 1
        if sym in nm: samples[ev][nm[sym] + off] += 1
addrs = sorted({a for c in samples.values() for a in c})
assert addrs, 'no fast-move samples'
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-f', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
loc = {}; cur = None; frames = []
def flush():
    if cur is not None:
        inner = frames[0][1] if frames else '?'
        outer = next((fl for fn, fl in reversed(frames) if 'monmove.c' in fl), inner)
        loc[cur] = (inner, outer)
i = 0
while i < len(out):
    if out[i].startswith('0x'):
        flush(); cur = int(out[i], 16); frames = []; i += 1
    else:
        frames.append((out[i], out[i + 1] if i + 1 < len(out) else '?')); i += 2
flush()
def lineno(s):
    m = re.search(r'monmove\.c:(\d+)', s); return int(m.group(1)) if m else None
# phase anchors found by content in the current source (v2.1+: object search shrank, line numbers moved)
_s = open('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/monmove.c').read().split('\n')
def _at(pat, after=1000):
    return next(i + 1 for i, l in enumerate(_s) if i + 1 > after and pat in l)
_e = _at('m_move_fast(mtmp)', 0)
PH = [(_e, 'entry, hide check, believed position, intent'), (_at('register coord *cp = gettrack(omx, omy);', _e) - 7, 'leprechaun, track following'),
      (_at('if ((!mtmp->mpeaceful || !rn2(10)) && !Is_rogue_level', _e), 'line of fire, load and likes'),
      (_at('register int minr = SQSRCHRADIUS', _e), 'object search'), (_at('/* can_tunnel: excluded */', _e) - 1, 'legal moves window'),
      (_at('register int i, j, nx, ny, nearer;', _e) - 1, 'candidate selection'), (_at('MT2_TRACE(mtmp, omx, omy, gx, gy', _e), 'move execution, display'),
      (_at(' postmov:', _e), 'post-move rules'), (_at('dochug_fast(mtmp)', _e), None)]
print('phase anchors', [a for a, _ in PH])
def phase(n):
    if n is None: return 'outside monmove.c (inlined helpers)'
    for (a, name), (b, _) in zip(PH, PH[1:]):
        if a <= n < b: return name
    return 'other monmove.c'
evs = ['cycles', 'br_misp_retired.all_branches', 'frontend_retired.dsb_miss', 'frontend_retired.l1i_miss']
lab = {'cycles': 'cycles', 'br_misp_retired.all_branches': 'mispredicts', 'frontend_retired.dsb_miss': 'DSB misses', 'frontend_retired.l1i_miss': 'L1i misses'}
for ev in evs:
    if ev not in samples: print('missing', ev, list(samples)); continue
fm_share = {ev: sum(samples[ev].values()) / max(1, totals[ev]) for ev in evs}
print('fast move share of whole process: ' + ', '.join(f'{lab[e]} {100*fm_share[e]:.1f}%' for e in evs))
ph = {ev: collections.Counter() for ev in evs}; ln = {ev: collections.Counter() for ev in evs}
for ev in evs:
    for a, c in samples[ev].items():
        inner, outer = loc[a]; n = lineno(outer)
        ph[ev][phase(n)] += c; ln[ev][(n, inner.split('/')[-1])] += c
print(f"\n{'phase (share of fast-move samples)':42s}" + ''.join(f'{lab[e]:>13s}' for e in evs))
names = [p for _, p in PH if p] + ['outside monmove.c (inlined helpers)', 'other monmove.c']
for p in names:
    row = [100 * ph[e][p] / max(1, sum(ph[e].values())) for e in evs]
    if max(row) > 0.05: print(f'{p:42s}' + ''.join(f'{v:12.1f}%' for v in row))
src = open('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/monmove.c').read().split('\n')
print('\ntop source lines by cycles (monmove.c line | innermost location | cycles% mispredicts% DSB% L1i%)')
tc = {e: max(1, sum(samples[e].values())) for e in evs}
byline = collections.defaultdict(lambda: collections.Counter())
for e in evs:
    for (n, inner), c in ln[e].items(): byline[n][e] += c
for n, c in sorted(byline.items(), key=lambda kv: -kv[1]["cycles"])[:int(os.environ.get("TOPN","32"))]:
    text = src[n - 1].strip()[:70] if n else ''
    print(f"{str(n):>5} {100*c['cycles']/tc['cycles']:5.1f} {100*c['br_misp_retired.all_branches']/tc['br_misp_retired.all_branches']:5.1f} {100*c['frontend_retired.dsb_miss']/tc['frontend_retired.dsb_miss']:5.1f} {100*c['frontend_retired.l1i_miss']/tc['frontend_retired.l1i_miss']:5.1f} | {text}")
