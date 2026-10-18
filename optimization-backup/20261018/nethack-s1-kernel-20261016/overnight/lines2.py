import re, sys, collections, subprocess
SP = sys.argv[1]; TW = '/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg_g/build/libnethack.so'
H = '/puffertank/experiments/nethack-scheduler-20261012/replay_sched6'
sm = {}
for l in open(f'{SP}/symmap2.txt'):
    k, s, ad = l.rstrip('\n').split('\t'); sm[k] = (s, int(ad, 16))
hn = {}
for l in subprocess.run(['nm', '-C', '--defined-only', H], capture_output=True, text=True).stdout.split('\n'):
    m = re.match(r'([0-9a-f]+) \S (.+)$', l)
    if m: hn[m.group(2)] = int(m.group(1), 16)
def load(f):
    c = {'l3': collections.Counter(), 'l2': collections.Counter()}
    for l in open(f):
        m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(.+?)\+0x([0-9a-f]+)\s+\((.*)\)\s*$', l)
        if not m: continue
        per, ev, sym, off, dso = int(m.group(1)), m.group(2), m.group(3), int(m.group(4), 16), m.group(5)
        c['l3' if 'l3_miss' in ev else 'l2'][(dso.split('/')[-1], sym, off)] += per
    return c
A = load(f'{SP}/rt450.txt'); Z = load(f'{SP}/rt0.txt')
def symq(binary, addrs):
    if not addrs: return []
    r = subprocess.run(['llvm-symbolizer', f'--obj={binary}', '--inlining', '--relative-address'], input='\n'.join(hex(x) for x in addrs) + '\n', capture_output=True, text=True).stdout
    blocks = r.strip('\n').split('\n\n'); out = []
    for bl in blocks:
        ls = bl.split('\n'); fr = []
        for i in range(0, len(ls) - 1, 2):
            fr.append(f'{ls[i+1].split("/")[-1]}({ls[i]})')
        out.append(' <- '.join(fr))
    return out
sites = sorted(set(A['l3']) | set(A['l2']))
tw = [k for k in sites if k[0] == 'libnethack.so' and k[1] in sm]; hs = [k for k in sites if 'replay_sched' in k[0] and k[1] in hn]
L = dict(zip(tw, symq(TW, [sm[k[1]][1] + k[2] for k in tw]))); L.update(dict(zip(hs, symq(H, [hn[k[1]] + k[2] for k in hs]))))
src = {}
def srcline(tag):
    m = re.match(r'([^:(]+):(\d+)', tag)
    if not m: return ''
    import glob
    f = m.group(1); n = int(m.group(2))
    if f not in src:
        g = glob.glob(f'/puffertank/experiments/nethack-engine-lines-20261014/engines/pk_lg_g/source/**/{f}', recursive=True) or glob.glob(f'/puffertank/experiments/nethack-scheduler-20261012/**/{f}', recursive=True)
        src[f] = open(g[0], errors='replace').read().split('\n') if g else []
    return src[f][n - 1].strip()[:110] if 0 < n <= len(src[f]) else ''
for ev in ('l3', 'l2'):
    T = sum(A[ev].values()); T0 = sum(Z[ev].values()); by = collections.Counter(); fn = {}
    for k, v in A[ev].items():
        t = L.get(k, f'{k[1]} [{k[0]}]'); t = re.sub(r':(\d+):\d+', r':\1', t)
        if k[0] == 'libnethack.so' and k[1] in sm and sm[k[1]][0] == 'diff': t = '~' + t
        by[t] += v
    print(f'===== {ev} misses at rt450: total {T:.3e} (rt0 {T0:.3e}, x{T/max(T0,1):.1f})')
    for t, v in by.most_common(40):
        first = t.lstrip('~').split(' <- ')[0]
        print(f'{100*v/T:5.1f}%  {t[:150]}\n          | {srcline(first)}')
# category roll-up (L3 misses at rt450 vs rt0), harness-only sites excluded
cats = [('harness (box-harness only)', r'replay_sched\.c|step_game|\(worker\)'),
        ('obs strings / messages (std::string)', r'basic_string|string_fortified|strlen|strcmp|strcpy|strcat|strstr|Sprintf|xname|doname|addtopl|remember_topl|show_topl|topl'),
        ('inventory + object lists (struct obj chains)', r'fill_obs|update_inventory|nobj|nexthere|g_at|sortloot|getobj|curr_mon_load|mt2_box_objects|nh_fobj|remove_object|hideunder|OBJ_AT|can_carry|autopick|select_rwep|objcat|shuffled_glyph|maybe_true_glyph|invent\.c|mkobj\.c'),
        ('RNG state (isaac64)', r'isaac64|rnd\.c'),
        ('vision arrays', r'vision\.c|vcs2|left_side|right_side|clear_path|couldsee'),
        ('level map / display (levl, glyphs)', r'display\.c|newsym|mapglyph|map_location|flush_screen|levl|TYP_AT|isok|is_pool|IS_DOOR'),
        ('monster structs + movement (monst, summaries)', r'monmove\.c|mon\.c|movemon|m_move|dochug|mfndpos|move_obj_at|movement_masks|worm|mcalc|dog'),
        ('env packer / mask (pufferlib nethack.h)', r'nethack\.h|nethack_pack_obs|compute_mask|tile_claim|ray_target'),
        ('tty / window / input state', r'getch|readchar|rhack|nhgetch|winrl\.cc:7[0-9][0-9]|clear_nhwindow|tty'),
        ('engine loop / allocator / other', r'.')]
for ev in ('l3',):
    T = sum(A[ev].values()); T0 = sum(Z[ev].values()); agg = collections.Counter(); agg0 = collections.Counter()
    def cat(k, L):
        t = L.get(k, f'{k[1]} [{k[0]}]')
        for nm, rx in cats:
            if re.search(rx, t + ' ' + k[1]): return nm
    for k, v in A[ev].items(): agg[cat(k, L)] += v
    print(f'\n===== {ev} misses by data structure, rt450 (share) | per-step increase vs rt0 is x{T/max(T0,1):.1f} overall')
    for nm, v in agg.most_common(): print(f'  {100*v/T:5.1f}%  {nm}')
