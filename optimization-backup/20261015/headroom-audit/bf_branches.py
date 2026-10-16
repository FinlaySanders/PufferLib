# per-branch census from precise samples: br_misp_retired.all_branches:upp and br_inst_retired.cond:upp (eventing IP = the branch);
# weights = sample periods; instruction kind from objdump; source from addr2line -i (innermost + outermost frames)
import collections, os, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
LIB = os.environ.get('LIB', '/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo_g/build/libnethack.so')
TAG = sys.argv[1] if len(sys.argv) > 1 else 'bf_br'
STEPS = float(os.environ.get('STEPS', '0'))  # agent steps covered by the sample window, for per-step numbers
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
W = {'misp': collections.Counter(), 'cond': collections.Counter()}; tot = collections.Counter(); outside = collections.Counter()
for l in open(f'{A}/{TAG}.script.txt', errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+)\+0x([0-9a-f]+)', l)
    if not m: continue
    per, ev, sym, off = int(m.group(1)), m.group(2), m.group(3), int(m.group(4), 16)
    k = 'misp' if 'br_misp' in ev else 'cond' if 'br_inst' in ev else None
    if not k: continue
    tot[k] += per
    if sym in nm: W[k][nm[sym] + off] += per
    else: outside[k] += per
print(f'mispredicts (weighted) {tot["misp"]:.3e}, outside libnethack {100*outside["misp"]/max(1,tot["misp"]):.1f}%; cond branches {tot["cond"]:.3e}')
print(f'whole-process mispredict rate per conditional branch {tot["misp"]/max(1,tot["cond"]):.4f}')
top = [a for a, _ in W['misp'].most_common(int(os.environ.get('TOPN', '60')))]
addrs = sorted(set(top))
dis = {}
for a in addrs:
    o = subprocess.run(['objdump', '-d', '--no-show-raw-insn', f'--start-address={hex(a)}', f'--stop-address={hex(a + 16)}', LIB], capture_output=True, text=True).stdout
    mm = re.search(r'^\s*' + format(a, 'x') + r':\s+(.+)$', o, re.M)
    dis[a] = mm.group(1).strip()[:34] if mm else '?'
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-f', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
loc = {}; cur = None; fr = []
for line in out:
    if line.startswith('0x'):
        if cur is not None: loc[cur] = fr
        cur = int(line, 16); fr = []
    else: fr.append(line)
if cur is not None: loc[cur] = fr
def srcline(f):
    m = re.match(r'(/\S+):(\d+)', f)
    if not m: return ''
    try: return open(m.group(1), errors='replace').read().split('\n')[int(m.group(2)) - 1].strip()[:60]
    except Exception: return ''
cum = 0
print(f"\n{'misp%':>6} {'cum%':>5} {'rate':>6} {'misp/step':>9}  instr | innermost (fn file:line) <- outermost | source")
for a in top:
    mi, co = W['misp'][a], W['cond'][a]; cum += mi
    fr = loc.get(a, []); fn = fr[0].split('.')[0] if fr else '?'; inner = fr[1].split('/')[-1].split(' ')[0] if len(fr) > 1 else '?'
    outer = (fr[-2].split('.')[0] + ' ' + fr[-1].split('/')[-1].split(' ')[0]) if len(fr) > 2 else ''
    rate = f'{mi/co:.3f}' if co else '  -  '
    ps = f'{mi/STEPS:9.2f}' if STEPS else '        -'
    print(f'{100*mi/tot["misp"]:6.2f} {100*cum/tot["misp"]:5.1f} {rate:>6} {ps}  {dis.get(a,"?"):34s} | {fn} {inner} <- {outer} | {srcline(fr[1]) if len(fr) > 1 else ""}')
# by function (innermost), all addresses
F = collections.Counter(); FC = collections.Counter()
allad = sorted(set(W['misp']) | set(W['cond']))
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-f', '-a'], input='\n'.join(hex(a) for a in allad) + '\n', capture_output=True, text=True).stdout.splitlines()
cur = None; fn0 = {}
for i, line in enumerate(out):
    if line.startswith('0x'): cur = int(line, 16); fn0[cur] = out[i + 1].split('.')[0] if i + 1 < len(out) else '?'
for a in allad: F[fn0.get(a, '?')] += W['misp'][a]; FC[fn0.get(a, '?')] += W['cond'][a]
print(f"\n{'misp%':>6} {'rate':>6}  innermost function")
for f, v in F.most_common(30): print(f'{100*v/tot["misp"]:6.2f} {v/max(1,FC[f]):6.3f}  {f}')
