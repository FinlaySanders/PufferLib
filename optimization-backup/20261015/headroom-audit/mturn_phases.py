# Monster-turn phase table: instructions per call (callgrind, self + callees at the call site), cycles and mispredicts (perf, innermost
# monmove.c frame), for dochug_fast and m_move_fast; phase boundaries by source content
import collections, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
SRC = '/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/monmove.c'
LIB = '/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo_g/build/libnethack.so'
s = open(SRC).read().split('\n')
def at(pat, after=0):
    return next(i + 1 for i, l in enumerate(s) if i + 1 > after and pat in l)
dc = at('dochug_fast(mtmp)', 1800); fm = at('m_move_fast(mtmp)', 1000)
PH = [
 (at('if (head_engr)', dc), 'D1 engraving wipe'),
 (at('set_apparxy(mtmp); /* believed hero position', dc), 'D2 hero guess + fear/range check'),
 (at('if (dist2(mtmp->mx, mtmp->my, mtmp->mux, mtmp->muy) <= 36) {', dc), 'D3 defensive/misc items'),
 (at('/* If monster is nearby you, and has to wield', dc), 'D4 wield + bribe'),
 (at('/*  Now the actual movement phase', dc), 'D5 move decision + spells'),
 (at('tmp = m_move_fast(mtmp);', dc), 'D6 call m_move_fast (body counted below)'),
 (at('if (tmp != 2) {', dc), 'D7 post-move fear/range recalc'),
 (at('switch (tmp) { /* for pets', dc), 'D8 post-move switch (offensive items)'),
 (at('if (!mtmp->mpeaceful || (Conflict && !resist', dc), 'D9 attack / talk tail'),
 (at('m_digweapon_check(mtmp, nix, niy)', dc) - 1, None),
 (fm, 'M1 entry, hide, hero guess, intent'),
 (at('register coord *cp = gettrack(omx, omy);', fm) - 7, 'M2 leprechaun, track following'),
 (at('if ((!mtmp->mpeaceful || !rn2(10)) && !Is_rogue_level', fm), 'M3 line of fire, load, likes'),
 (at('register int minr = SQSRCHRADIUS', fm), 'M4 object search'),
 (at('/* can_tunnel: excluded */', fm) - 1, 'M5 legal-move window'),
 (at('register int i, j, nx, ny, nearer;', fm) - 1, 'M6 selection'),
 (at('MT2_TRACE(mtmp, omx, omy, gx, gy', fm), 'M7 move execution'),
 (at(' postmov:', fm), 'M8 post-move rules + display'),
 (at('dochug_fast(mtmp)', fm), None),
]
def phase(n):
    for (a, name), (b, _) in zip(PH, PH[1:]):
        if name and a <= n < b: return name
    return None
# callgrind: per-line self Ir and call costs from callgrind_annotate on monmove.c
out = subprocess.run(['callgrind_annotate', f'{A}/mt_cg.out', SRC], capture_output=True, text=True).stdout.split('\n')
sec = False; ln = None; IR = collections.Counter(); calls = collections.Counter()
for l in out:
    if re.match(r'-- (User|Auto)-annotated source:', l): sec = l.rstrip().endswith('src/monmove.c'); ln = None; continue
    if not sec: continue
    m = re.match(r'-- line (\d+) -+', l)
    if m: ln = int(m.group(1)); continue
    if ln is None: continue
    m = re.match(r'\s*([\d,]+|\.)\s+(\(\s*[\d.]+%\))?\s{1,2}(.*)$', l)
    if not m: continue
    txt = m.group(3); v = 0 if m.group(1) == '.' else int(m.group(1).replace(',', ''))
    if txt.startswith('=>'):
        p = phase(ln - 1)
        if p and v: IR[p] += v; calls[(p, re.sub(r' \(\d+x\)', '', txt[3:]).split('/')[-1][:48])] += v
        continue
    p = phase(ln)
    if p: IR[p] += v
    ln += 1
# call counts from the annotated call sites: "=> file:func (Nx)"
ccount = collections.Counter()
for l in out:
    m = re.search(r'=> \S+:(\w+)(?:\.lto_priv\.\d+)?(?:\'\d+)? \(([\d,]+)x\)', l)
    if m: ccount[m.group(1)] += int(m.group(2).replace(',', ''))
def ncalls(fn): return ccount[fn]
STEPS = 64 * 512
nf, nd = ncalls('m_move_fast'), ncalls('dochug_fast')
print(f'per agent step: dochug_fast {nd/STEPS:.1f} calls, m_move_fast {nf/STEPS:.1f} calls')
tot = sum(IR.values())
print(f"\n{'phase':44s} {'instr/call':>10s}")
for _, name in PH:
    if not name: continue
    per = nd if name.startswith('D') else nf
    print(f'{name:44s} {IR[name]/max(1,per):10.1f}')
print('\nbiggest callee costs by phase (instructions per call of the phase owner)')
for (p, f), v in sorted(calls.items(), key=lambda kv: -kv[1])[:24]:
    per = nd if p.startswith('D') else nf
    print(f'  {v/max(1,per):8.1f}  {p[:30]:30s} {f}')
