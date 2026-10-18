# Monster-subsystem scoreboard for one gold profile: per phase and per line -- instructions per fast move (callgrind), share of step
# cycles, mispredicts / DSB misses / L1i misses per agent step (perf). Code is attributed to the innermost monmove.c frame that lies in
# a phase range; addresses with no such frame are attributed by function symbol.  usage: score.py <tag> [lines]
import re, sys, subprocess, collections, json
from pathlib import Path
T = sys.argv[1]; SHOW_LINES = len(sys.argv) > 2
K = '/puffertank/experiments/nethack-s1-kernel-20261016/gold'; N = '/puffertank/experiments/nethack-engine-lines-20261014/engines'
LIB = f'{N}/gold_{T}/build/libnethack.so'; SRC = f'{N}/gold_{T}/source/src/monmove.c'
src = open(SRC).read().split('\n')
def line_of(pat): return next(i for i, l in enumerate(src) if pat in l) + 1
def def_of(pat): return next(i for i, l in enumerate(src) if l.startswith(pat)) + 1
R = [('dispatch', def_of('distfleeck(mtmp, inrange, nearby, scared)'), def_of('distfleeck(mtmp, inrange, nearby, scared)') + 55),
     ('elig', def_of('dochug(mtmp)') - 1, line_of('if (nh_mt2_fast && mt2_eligible(mtmp))') + 2),
     ('elig', def_of('mt2_hero_bad(void)') - 2, def_of('nh_lined_geom(const struct monst *m)') - 3),
     ('entry', def_of('nh_lined_geom(const struct monst *m)') - 2, def_of('nh_lined_geom(const struct monst *m)') + 5),
     ('entry', def_of('m_move_fast(mtmp)'), line_of('register int minr = SQSRCHRADIUS; /* not too far away */') - 1),
     ('search', line_of('register int minr = SQSRCHRADIUS; /* not too far away */'), line_of('/* can_tunnel: excluded */') - 1),
     ('search', def_of('mt2_in_shop(int x, int y)') - 2, def_of('m_move_fast(mtmp)') - 2),
     ('window+selection', line_of('/* can_tunnel: excluded */'), line_of('MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);')),
     ('execution', line_of('MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);') + 1, line_of(' postmov:') - 1),
     ('post-move', line_of(' postmov:'), def_of('dochug_fast(mtmp)') - 3),
     ('dispatch', def_of('dochug_fast(mtmp)') - 2, def_of('m_digweapon_check(mtmp, nix, niy)') - 3),
     ('search', def_of('nh_fobj_build(void)') - 2, def_of('mt2_box_objects(int lx, int hx, int ly, int hy, struct obj **list, unsigned char mm)') + 45),
     ('dispatch', def_of('set_apparxy(mtmp)') - 2, def_of('set_apparxy(mtmp)') + 75),
     ('slow path', def_of('m_move(mtmp, after)'), def_of('m_move(mtmp, after)') + 760)]
def phase_of_line(n):
    for name, lo, hi in R:
        if lo <= n <= hi: return name
    return None
SYMPHASE = {'movemon': 'movemon', 'mcalcdistress': 'upkeep (mcalcdistress, mcalcmove)', 'mcalcmove': 'upkeep (mcalcdistress, mcalcmove)',
            'mfndpos_masked': 'slow path', 'm_move': 'slow path', 'dog_move': 'slow path', 'dmonsfree': 'movemon',
            'isaac64_update': 'RNG refill', 'moveloop': 'upkeep (mcalcdistress, mcalcmove)', 'find_offensive': 'dispatch', 'can_carry': 'search', 'onscary': 'search',
            'newsym': 'post-move', 'lined_up': 'entry', 'mattacku': 'dispatch'}
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
def frames_of(addrs):
    out = subprocess.run(['addr2line', '-e', LIB, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
    res = {}; cur = None; fr = []
    for line in out:
        if line.startswith('0x'):
            if cur is not None: res[cur] = fr
            cur = int(line, 16); fr = []
        else: fr.append(line)
    if cur is not None: res[cur] = fr
    return res
def classify(fr):
    for f in fr:
        m = re.search(r'/src/monmove\.c:(\d+)', f)
        if m:
            ph = phase_of_line(int(m.group(1)))
            if ph: return ph, int(m.group(1))
    return None, None
# ---------------- perf ----------------
def perf(tag):
    path = f'{K}/{T}/{tag}.script.txt'
    try: lines = open(path, errors='replace').read().split('\n')
    except FileNotFoundError: return None
    W = collections.defaultdict(collections.Counter); TOT = collections.Counter(); SYM = collections.defaultdict(collections.Counter)
    for l in lines:
        m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)', l)
        if not m: continue
        ev = m.group(2).split('/')[-2] if '/' in m.group(2) else m.group(2).rstrip(':')
        ev = 'cycles' if 'cycles' in ev else 'misp' if 'br_misp' in ev else 'dsb' if 'dsb' in ev else 'l1i' if 'l1i' in ev else ev
        TOT[ev] += int(m.group(1)); SYM[ev][m.group(3)] += int(m.group(1))
        if m.group(3) in nm: W[ev][nm[m.group(3)] + int(m.group(4), 16)] += int(m.group(1))
    sps = float(re.findall(r'sps=([\d.]+)', open(f'{K}/{T}/run_{tag}.log').read())[-1]); steps = sps * 45.0
    return W, TOT, SYM, steps
P = {}
for tag in ('rec1', 'rec2'):
    r = perf(tag)
    if r: P[tag] = r
addrs = set()
for tag in P:
    for ev in P[tag][0]: addrs |= set(P[tag][0][ev])
# ---------------- callgrind ----------------
cg = open(f'{K}/{T}/cg.out', errors='replace').read().split('\n')
fnames = {}; obn = {}; cur_ob = cur_fn = cfn = None; last = 0; pend = False
selfc = collections.Counter(); arcs = collections.Counter(); calls = collections.Counter()
def pos(tok, last):
    if tok == '*': return last
    if tok[0] in '+-':
        v = int(tok[1:], 16) if tok[1:].startswith('0x') else int(tok[1:])
        return last + v if tok[0] == '+' else last - v
    return int(tok, 16) if tok.startswith('0x') else int(tok)
for l in cg:
    if not l: continue
    m = re.match(r'^(ob|fn|cob|cfn|fl|fi|fe|cfi|cfl)=\((\d+)\)(?: (.*))?$', l)
    if m:
        k, i, x = m.groups()
        if k in ('ob', 'cob'):
            if x: obn[i] = x
            if k == 'ob': cur_ob = i
        elif k in ('fn', 'cfn'):
            if x: fnames[i] = x
            if k == 'fn': cur_fn = i
            else: cfn = i
        continue
    if l.startswith('calls='):
        pend = True; calls[fnames.get(cfn)] += int(l.split()[0][6:]); continue
    if l[0] in '0123456789+-*':
        p = l.split(); a = pos(p[0], last); last = a
        inlib = obn.get(cur_ob, '').endswith('libnethack.so')
        if pend:
            if inlib and len(p) >= 3: arcs[(a, fnames.get(cfn))] += int(p[2])
            pend = False; continue
        if inlib and len(p) >= 3: selfc[a] += int(p[2])
addrs |= set(selfc) | set(a for a, _ in arcs)
FR = frames_of(sorted(addrs))
NF = calls.get('m_move_fast.lto_priv.0') or calls.get('m_move_fast')
STEPS_CG = 64 * 512
def addr_phase(a, sym=None):
    ph, ln = classify(FR.get(a, []))
    if ph: return ph, ln
    return SYMPHASE.get(base_sym(sym)), None
INS = collections.Counter(); INSL = collections.Counter(); INSC = collections.Counter()
# self instructions: need the symbol of each address for the fallback: map by nm ranges
def base_sym(s):
    return re.sub(r'\.(localalias|lto_priv|cold|part|isra|constprop)(\.\d+)?', '', s or '') if s else s
syms = sorted((v, k) for k, v in nm.items() if 'localalias' not in k)
import bisect
svals = [v for v, _ in syms]
def sym_of(a):
    i = bisect.bisect_right(svals, a) - 1
    return syms[i][1] if i >= 0 else None
for a, v in selfc.items():
    ph, ln = addr_phase(a, sym_of(a))
    if ph: INS[ph] += v
    if ln: INSL[ln] += v
for (a, callee), v in arcs.items():
    ph, ln = classify(FR.get(a, []))
    if ph and SYMPHASE.get(base_sym(callee)) is None and not (callee or '').startswith(('m_move_fast', 'dochug_fast')):
        INS[ph] += v  # inclusive cost of a callee called from this phase (callees with their own phase are counted there)
        if ln: INSC[(ln, base_sym(callee))] += v
# ---------------- report ----------------
order = ['elig', 'dispatch', 'entry', 'search', 'window+selection', 'execution', 'post-move', 'slow path', 'movemon',
         'upkeep (mcalcdistress, mcalcmove)', 'RNG refill']
PH = {}
for tag in P:
    W, TOT, SYM, steps = P[tag]
    for ev in W:
        acc = collections.Counter()
        for a, v in W[ev].items():
            ph, ln = addr_phase(a, sym_of(a))
            if ph: acc[ph] += v
        PH[ev] = (acc, TOT[ev], steps)
J = {'tag': T, 'fast_per_step': NF / STEPS_CG, 'phases': {}, 'sites': {}}
print(f'== {T}: fast moves in the callgrind window {NF}, {NF / STEPS_CG:.1f} per step')
hdr = f"{'phase':36s} {'instr/fast move':>15s} {'cycles %':>9s} {'misp/step':>10s} {'dsb/step':>9s} {'l1i/step':>9s}"
print(hdr)
tot = collections.Counter()
for ph in order:
    row = [f'{ph:36s}', f'{INS[ph] / NF:15.1f}']
    tot['ins'] += INS[ph]
    for ev, scale in (('cycles', 'pct'), ('misp', 'step'), ('dsb', 'step'), ('l1i', 'step')):
        if ev in PH:
            acc, tt, steps = PH[ev]
            row.append(f'{100 * acc[ph] / tt:9.2f}' if scale == 'pct' else f'{acc[ph] / steps:10.1f}' if ev == 'misp' else f'{acc[ph] / steps:9.1f}')
            tot[ev] += acc[ph]
        else: row.append(f'{"-":>9s}')
    J['phases'][ph] = {'ins': INS[ph] / NF, **{ev: (100 * PH[ev][0][ph] / PH[ev][1] if ev == 'cycles' else PH[ev][0][ph] / PH[ev][2]) for ev in PH}}
    print(' '.join(row))
row = [f'{"monster subsystem total":36s}', f'{tot["ins"] / NF:15.1f}']
for ev in ('cycles', 'misp', 'dsb', 'l1i'):
    if ev in PH:
        acc, tt, steps = PH[ev]
        row.append(f'{100 * tot[ev] / tt:9.2f}' if ev == 'cycles' else f'{tot[ev] / steps:10.1f}' if ev == 'misp' else f'{tot[ev] / steps:9.1f}')
print(' '.join(row))
for ev in ('cycles', 'misp', 'dsb', 'l1i'):
    if ev in PH: print(f'  whole step {ev}: {PH[ev][1] / PH[ev][2]:.0f} per step')
J['step'] = {ev: PH[ev][1] / PH[ev][2] for ev in PH}
if SHOW_LINES and 'misp' in PH:
    LM = collections.Counter(); LC = collections.Counter()
    W, TOT, SYM, steps = P['rec1']
    for a, v in W['misp'].items():
        ph, ln = classify(FR.get(a, []))
        if ln: LM[ln] += v
    for a, v in W['cycles'].items():
        ph, ln = classify(FR.get(a, []))
        if ln: LC[ln] += v
    print('top lines by mispredicts per step (instr per fast move, cycles %):')
    for ln, v in LM.most_common(40):
        print(f'  {ln:5d} {phase_of_line(ln):17s} misp {v / steps:6.1f}  instr {INSL[ln] / NF:6.1f}  cyc {100 * LC[ln] / TOT["cycles"]:5.2f}%  {src[ln - 1].strip()[:90]}')

if SHOW_LINES:
    TL = collections.Counter()
    for ln, v in INSL.items(): TL[(ln, '')] += v
    for (ln, cal), v in INSC.items(): TL[(ln, cal)] += v
    J['lines_ins'] = {f'{ln}|{cal}': v / NF for (ln, cal), v in TL.items()}
    print('top lines by instructions per fast move (self, or a callee called from the line):')
    for (ln, cal), v in TL.most_common(40):
        print(f'  {ln:5d} {str(phase_of_line(ln)):17s} {v / NF:7.1f}  {("-> " + cal) if cal else "":28s} {src[ln - 1].strip()[:80]}')
if len(sys.argv) > 2:
    r3 = None
    try:
        lines3 = open(f'{K}/{T}/rec3.script.txt', errors='replace').read().split('\n'); r3 = True
    except FileNotFoundError: pass
    if r3:
        WB = collections.Counter(); TB = 0
        for l in lines3:
            m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)', l)
            if not m or 'br_misp' not in m.group(2): continue
            TB += int(m.group(1))
            if m.group(3) in nm: WB[nm[m.group(3)] + int(m.group(4), 16)] += int(m.group(1))
        steps3 = float(re.findall(r'sps=([\d.]+)', open(f'{K}/{T}/run_rec3.log').read())[-1]) * 45.0
        F3 = frames_of(sorted(WB))
        BL = collections.Counter(); BPH = collections.Counter()
        for a, v in WB.items():
            fr = F3.get(a, [])
            inner = fr[0] if fr else '?'
            ph, ln = classify(fr)
            if not ph: ph = SYMPHASE.get(base_sym(sym_of(a)))
            BPH[ph] += v
            BL[(re.sub(r'^.*/(src|include|win/rl)/', '', inner.split(' (')[0]), ph)] += v
        J['precise_total'] = TB / steps3
        J['precise_phase'] = {str(p): v / steps3 for p, v in BPH.items()}
        for (loc, ph), v in BL.items():
            f, _, ln = loc.rpartition(':')
            stext = ''
            for d in ('src', 'include', 'win/rl', 'win/share'):
                q = Path(f'{N}/gold_{T}/source/{d}/{f}')
                if q.exists() and ln.isdigit():
                    stext = q.read_text(errors='replace').split('\n')[int(ln) - 1].strip(); break
            key = f'{f}|{stext}' if stext else loc
            J['sites'].setdefault(key, {'loc': loc, 'ph': str(ph), 'misp': 0.0})['misp'] += v / steps3
        print(f'PRECISE (PEBS) branch misses: {TB / steps3:.0f} per step; by phase: ' + ', '.join(f'{p} {v / steps3:.1f}' for p, v in BPH.most_common() if p))
        print('top mispredicting branches (innermost source line of the branch itself):')
        for (loc, ph), v in BL.most_common(45):
            f, _, ln = loc.rpartition(':')
            txt = ''
            try:
                if f.endswith('monmove.c'): txt = src[int(ln) - 1].strip()[:90]
            except Exception: pass
            print(f'  {v / steps3:6.1f}  {str(ph):17s} {loc:28s} {txt}')

json.dump(J, open(f'{K}/{T}/score.json', 'w'), indent=1)
