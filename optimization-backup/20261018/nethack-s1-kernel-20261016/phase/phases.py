# per-phase cost of the fast monster turn (v2.4a twin mb_all_g): instructions from callgrind (--dump-instr) incl. callee arcs,
# cycles and mispredicts from perf samples; an address belongs to the innermost monmove.c frame that lies in a phase range
import re, sys, subprocess, collections
K = '/puffertank/experiments/nethack-s1-kernel-20261016/phase'
LIB = '/puffertank/experiments/nethack-engine-lines-20261014/engines/mb_all_g/build/libnethack.so'
SRC = '/puffertank/experiments/nethack-engine-lines-20261014/engines/mb_all_g/source/src/monmove.c'
src = open(SRC).read().split('\n')
def line_of(pat): return next(i for i, l in enumerate(src) if pat in l) + 1
def def_of(pat): return next(i for i, l in enumerate(src) if l.startswith(pat)) + 1
R = [  # (name, lo, hi) inclusive monmove.c line ranges
    ('dispatch', def_of('distfleeck(mtmp, inrange, nearby, scared)'), def_of('distfleeck(mtmp, inrange, nearby, scared)') + 55),
    ('dochug entry+elig', def_of('dochug(mtmp)') - 1, line_of('if (nh_mt2_fast && mt2_eligible(mtmp))') + 2),
    ('dochug entry+elig', def_of('mt2_hero_bad(void)') - 2, def_of('nh_lined_geom(const struct monst *m)') - 3),
    ('entry', def_of('m_move_fast(mtmp)'), line_of('register int minr = SQSRCHRADIUS; /* not too far away */') - 1),
    ('search', line_of('register int minr = SQSRCHRADIUS; /* not too far away */'), line_of('/* can_tunnel: excluded */') - 1),
    ('search', def_of('mt2_in_shop(int x, int y)') - 2, def_of('m_move_fast(mtmp)') - 2),
    ('window+selection', line_of('/* can_tunnel: excluded */'), line_of('MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);')),
    ('execution', line_of('MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);') + 1, line_of(' postmov:') - 1),
    ('post-move', line_of(' postmov:'), def_of('dochug_fast(mtmp)') - 3),
    ('dispatch', def_of('dochug_fast(mtmp)') - 2, def_of('m_digweapon_check(mtmp, nix, niy)') - 3),
    ('search', def_of('nh_fobj_build(void)') - 2, def_of('mt2_box_objects(int lx, int hx, int ly, int hy, struct obj **list, unsigned char mm)') + 45),
    ('dispatch', def_of('set_apparxy(mtmp)') - 2, def_of('set_apparxy(mtmp)') + 75),
]
def phase_of_line(n):
    for name, lo, hi in R:
        if lo <= n <= hi: return name
    return None
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
def classify(addrs):
    out = subprocess.run(['addr2line', '-e', LIB, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
    res = {}; cur = None; frames = []
    def flush():
        if cur is None: return
        ph = None
        for f in frames:  # innermost first
            m = re.search(r'/src/monmove\.c:(\d+)', f)
            if m:
                ph = phase_of_line(int(m.group(1)))
                if ph: break
        res[cur] = ph
    for line in out:
        if line.startswith('0x'): flush(); cur = int(line, 16); frames = []
        else: frames.append(line)
    flush(); return res
# ---- callgrind: per-instruction self costs and call arcs (positions are compressed: +n / -n / * relative to the last) ----
cg = open(f'{K}/phase.cg.out', errors='replace').read().split('\n')
fnames = {}; obnames = {}; cur_ob = cur_fn = None; cfn = cob = None; last_addr = 0; in_call = False
selfc = collections.Counter(); arcs = collections.Counter(); fnbase = {}
def pos(tok, last):
    if tok == '*': return last
    if tok.startswith('+'): return last + int(tok[1:], 16 if tok[1:].startswith('0x') else 10) if not tok[1:].startswith('0x') else last + int(tok[3:], 16)
    if tok.startswith('-'): return last - (int(tok[3:], 16) if tok[1:].startswith('0x') else int(tok[1:]))
    return int(tok, 16) if tok.startswith('0x') else int(tok)
pending_call = None
for l in cg:
    if not l: continue
    m = re.match(r'^(ob|fn|cob|cfn|fl|fi|fe|cfi|cfl)=\((\d+)\)(?: (.*))?$', l)
    if m:
        k, i, nmx = m.groups()
        if k in ('ob', 'cob'):
            if nmx: obnames[i] = nmx
            if k == 'ob': cur_ob = i
            else: cob = i
        elif k in ('fn', 'cfn'):
            if nmx: fnames[i] = nmx
            if k == 'fn': cur_fn = i
            else: cfn = i
        continue
    if l.startswith('calls='): pending_call = True; continue
    if l[0] in '0123456789+-*':
        parts = l.split()
        a = pos(parts[0], last_addr); last_addr = a
        if pending_call:
            if obnames.get(cur_ob, '').endswith('libnethack.so'): arcs[(a, fnames.get(cfn))] += int(parts[2]) if len(parts) > 2 else 0
            pending_call = None; continue
        if obnames.get(cur_ob, '').endswith('libnethack.so') and len(parts) >= 3:
            selfc[a] += int(parts[2])
            fn = fnames.get(cur_fn)
            if fn and (fn not in fnbase or a < fnbase[fn]): fnbase[fn] = a
base = 0  # callgrind reports file-relative addresses for this library
NF = 3782548
addrs = sorted(set(a - base for a in selfc) | set(a - base for a, _ in arcs))
cls = classify(addrs)
P = collections.Counter(); PC = collections.defaultdict(collections.Counter)
for a, v in selfc.items():
    ph = cls.get(a - base)
    if ph: P[ph] += v
for (a, callee), v in arcs.items():
    ph = cls.get(a - base)
    if ph: P[ph] += v; PC[ph][callee] += v
print('ranges:', R)
print('instructions per fast move by phase (self incl. inlined helpers + called functions):')
tot = sum(P.values())
for ph, v in sorted(P.items(), key=lambda kv: -kv[1]):
    top = ', '.join(f'{c} {w/NF:.0f}' for c, w in PC[ph].most_common(4))
    print(f'  {ph:20s} {v/NF:7.1f}   [calls: {top}]')
print(f'  {"total":20s} {tot/NF:7.1f}')
# ---- perf: cycles and mispredicts per phase ----
W = {'c': collections.Counter(), 'm': collections.Counter()}; T = collections.Counter(); byfn = {'c': collections.Counter(), 'm': collections.Counter()}
for l in open(f'{K}/phase_rec.script.txt', errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)', l)
    if not m: continue
    k = 'c' if 'cycles' in m.group(2) else 'm' if 'br_misp' in m.group(2) else None
    if not k: continue
    T[k] += int(m.group(1))
    if m.group(3) in nm: W[k][nm[m.group(3)] + int(m.group(4), 16)] += int(m.group(1)); byfn[k][m.group(3)] += int(m.group(1))
pa = sorted(set(W['c']) | set(W['m']))
pcls = classify(pa)
PP = {'c': collections.Counter(), 'm': collections.Counter()}
for a in pa:
    ph = pcls.get(a)
    if ph:
        for k in 'cm': PP[k][ph] += W[k][a]
print('share of all step cycles / mispredicts by phase (self + inlined; called functions not included):')
for ph in sorted(PP['c'], key=lambda p: -PP['c'][p]):
    print(f'  {ph:20s} cycles {100*PP["c"][ph]/T["c"]:5.1f}%  mispredicts {100*PP["m"][ph]/T["m"]:5.1f}%')
print(f'  {"sum":20s} cycles {100*sum(PP["c"].values())/T["c"]:5.1f}%  mispredicts {100*sum(PP["m"].values())/T["m"]:5.1f}%')
print('top functions by cycles (self):', ', '.join(f'{f} {100*v/T["c"]:.1f}%' for f, v in byfn['c'].most_common(12)))
