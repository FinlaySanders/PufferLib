# cycles attribution of the waste-census routines in the PGO debug twin (v1.9; these routines are identical in v2.1):
# a sample counts toward the innermost listed function in its inline chain, else toward its symbol
import collections, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
import os
LIB = os.environ.get('LIB', '/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo_g/build/libnethack.so')
SCRIPT = os.environ.get('SCRIPT', 'fmg_rec2')
T = ['m_move_fast', 'dochug_fast', 'mfndpos', 'm_move', 'fill_obs', 'nle_rl_fill_obs', 'isaac64_update', 'dog_move', 'mattacku', 'vision_recalc', 'view_from', 'movemon', 'dmonsfree', 'mcalcdistress', 'mon_regen', 'were_change', 'flush_screen', 'display_nhwindow', 'curs', 'bot', 'dosearch0', 'nh_timeout',
     'find_offensive', 'lined_up', 'weight_cap', 'acurr', 'acurrstr', 'newsym', 'nh_newsym_moved_far', 'mcalcmove', 'moveloop', 'nh_display_sense_recalc',
     'any_light_source', 'clear_splitobjs', 'minliquid', 'vision_recalc', 'dochugw', 'dochug', 'inv_weight', 'near_capacity', 'calc_capacity', 'encumber_msg',
     'update_blstats', 'print_glyph', 'show_glyph', 'feel_location', 'm_at', 't_at', 'domove', 'rhack', 'u_wipe_engr', 'wipe_engr_at']
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
ev_want = sys.argv[1] if len(sys.argv) > 1 else 'cycles'
S = collections.Counter(); tot = 0; symc = collections.Counter()
for l in open(f'{A}/{SCRIPT}.script.txt', errors='replace'):
    m = re.search(r'(cpu_core/)?([a-z0-9_.]+)/?[a-z]*:\s+[0-9a-f]+\s+(\S+)\+0x([0-9a-f]+)', l)
    if not m or m.group(2) != ev_want: continue
    tot += 1
    if m.group(3) in nm: S[nm[m.group(3)] + int(m.group(4), 16)] += 1
    symc[m.group(3)] += 1
addrs = sorted(S)
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-f', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
chains = {}; cur = None; fr = []
for line in out:
    if line.startswith('0x'):
        if cur is not None: chains[cur] = fr
        cur = int(line, 16); fr = []
    elif not line.startswith('/') and not line.startswith('??:'):
        fr.append(line.split('.')[0])
if cur is not None: chains[cur] = fr
cat = collections.Counter(); line_mm = collections.Counter()
tset = set(T)
for a, n in S.items():
    fr = chains.get(a, [])
    k = next((f for f in fr if f in tset), None)
    cat[k or 'other'] += n
print(f'{ev_want}: {tot} samples')
for k, n in cat.most_common():
    if k != 'other': print(f'  {k:26s} {100*n/tot:6.2f}%')
print('  other', f'{100*cat["other"]/tot:6.2f}%')
if len(sys.argv) > 2:
    want = sys.argv[2]
    out = subprocess.run(['addr2line', '-e', LIB, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
    locs = {}; cur = None; fl = []
    for line in out:
        if line.startswith('0x'):
            if cur is not None: locs[cur] = fl
            cur = int(line, 16); fl = []
        else: fl.append(line.split(' (')[0].split('/')[-1])
    if cur is not None: locs[cur] = fl
    L = collections.Counter()
    for a, n in S.items():
        fr = chains.get(a, []); k = next((f for f in fr if f in tset), None)
        if k == want:
            i = fr.index(k); L[locs[a][0] + (' <- ' + locs[a][i] if i else '')] += n
    for k, n in L.most_common(25): print(f'    {100*n/tot:5.2f}%  {k}')
