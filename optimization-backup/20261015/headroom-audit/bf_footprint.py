# code footprint of the measured window from callgrind --dump-instr=yes --compress-pos=no --compress-strings=no:
# exclusive Ir per instruction address -> distinct 64-byte code lines, how many lines cover 50/90/99% of instructions, per function
import collections, re, sys
f = sys.argv[1] if len(sys.argv) > 1 else '/puffertank/experiments/nethack-headroom-20261015/bf_cg.out'
STEPS = float(sys.argv[2]) if len(sys.argv) > 2 else 64 * 512
ir = collections.Counter(); fnir = collections.Counter(); fnlines = collections.defaultdict(set); fn = '?'; skip = False; obj = '?'
for l in open(f, errors='replace'):
    if l.startswith('fn='): fn = l[3:].strip(); continue
    if l.startswith('ob='): obj = l[3:].strip(); continue
    if l.startswith('calls='): skip = True; continue
    if l.startswith('0x'):
        if skip: skip = False; continue
        p = l.split()
        if len(p) >= 3:
            a = int(p[0], 16); c = int(p[2]); ir[a] += c; fnir[fn] += c; fnlines[fn].add(a >> 6)
tot = sum(ir.values())
lines = collections.Counter()
for a, c in ir.items(): lines[a >> 6] += c
cs = sorted(lines.values(), reverse=True)
print(f'instructions {tot:.4e} = {tot/STEPS:.0f} per agent step; distinct code lines {len(cs)} ({len(cs)*64/1024:.0f} KB)')
acc = 0; marks = [0.5, 0.9, 0.95, 0.99, 0.999]; i = 0
for n, c in enumerate(cs, 1):
    acc += c
    while i < len(marks) and acc >= marks[i] * tot:
        print(f'  {100*marks[i]:5.1f}% of instructions in {n:6d} lines = {n*64/1024:7.1f} KB'); i += 1
print('\nfunctions by instructions (share, KB of distinct code lines touched, instructions per step)')
for fname, c in fnir.most_common(40):
    print(f'  {100*c/tot:5.2f}%  {len(fnlines[fname])*64/1024:6.1f} KB  {c/STEPS:8.0f}  {fname[:70]}')
big = sorted(fnlines.items(), key=lambda kv: -len(kv[1]))[:15]
print('\nlargest code footprints (KB) among executed functions')
for fname, s in big: print(f'  {len(s)*64/1024:6.1f} KB  {100*fnir[fname]/tot:5.2f}%  {fname[:70]}')
