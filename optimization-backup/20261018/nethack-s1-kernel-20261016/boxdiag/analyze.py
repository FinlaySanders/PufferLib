import re, glob, statistics as st, collections
B = '/puffertank/experiments/nethack-s1-kernel-20261016/boxdiag'
R = collections.defaultdict(list)
for l in open(f'{B}/RUNS.txt'):
    m = re.match(r'(pkd(best\d)r(\d)) t0=([\d.]+) t1=([\d.]+).*?warm_seconds=([\d.]+).*?seconds=([\d.]+).*?sps=([\d.]+)', l)
    if not m: continue
    tag, e, t0, t1, ws, s, sps = m.group(1), m.group(2), float(m.group(4)), float(m.group(5)), float(m.group(6)), float(m.group(7)), float(m.group(8))
    S = [tuple(map(float, x.split())) for x in open(f'{B}/samples_{tag}.txt') if len(x.split()) == 4]
    meas = [x for x in S if x[0] >= t1 - s and x[0] <= t1]
    warm = [x for x in S if x[0] < t1 - s]
    st_txt = open(f'{B}/stat_{tag}.txt').read() if glob.glob(f'{B}/stat_{tag}.txt') else ''
    def ev(name):
        m2 = re.search(r'([\d,]+)\s+' + re.escape(name), st_txt); return float(m2.group(1).replace(',', '')) if m2 else float('nan')
    pc, pi, ec, ei = ev('cpu_core/cycles/u'), ev('cpu_core/instructions/u'), ev('cpu_atom/cycles/u'), ev('cpu_atom/instructions/u')
    pl2, pllc, el2, ellc = ev('cpu_core/mem_load_retired.l2_miss/u'), ev('cpu_core/longest_lat_cache.miss/u'), ev('cpu_atom/mem_load_uops_retired.l2_miss/u'), ev('cpu_atom/longest_lat_cache.miss/u')
    R[e].append(dict(sps=sps, pm=st.mean(x[2] for x in meas), em=st.mean(x[3] for x in meas), temp=max(x[1] for x in meas),
                     tw=st.mean(x[1] for x in meas), pmw=st.mean(x[2] for x in warm) if warm else float('nan'), pipc=pi / pc, eipc=ei / ec,
                     ins=(pi + ei), pl2k=1000 * pl2 / pi, el2k=1000 * el2 / ei, pllck=1000 * pllc / pi, ellck=1000 * ellc / ei))
print('BOXDIAG (box runs, measured window 8192 steps ~18 s, 3 alternated reps per engine):')
for e, v in R.items():
    f = lambda k: st.mean(x[k] for x in v)
    print(f'  {e}: sps {f("sps"):,.0f} (reps {", ".join(f"{x[chr(115)+chr(112)+chr(115)]:,.0f}" for x in v)}), P MHz {f("pm"):,.0f} (warm-up {f("pmw"):,.0f}), '
          f'E MHz {f("em"):,.0f}, temp mean {f("tw"):.1f} max {max(x["temp"] for x in v):.0f} C, IPC P {f("pipc"):.2f} E {f("eipc"):.2f}, '
          f'L2 miss/kinstr P {f("pl2k"):.3f} E {f("el2k"):.3f}, LLC miss/kinstr P {f("pllck"):.3f} E {f("ellck"):.3f}')
if 'best2' in R and 'best5' in R:
    a, b = R['best2'], R['best5']; g = lambda v, k: st.mean(x[k] for x in v)
    print(f'  best5 vs best2: sps {100*(g(b,"sps")/g(a,"sps")-1):+.2f}%, P MHz {100*(g(b,"pm")/g(a,"pm")-1):+.2f}%, E MHz {100*(g(b,"em")/g(a,"em")-1):+.2f}%, '
          f'IPC P {100*(g(b,"pipc")/g(a,"pipc")-1):+.2f}% E {100*(g(b,"eipc")/g(a,"eipc")-1):+.2f}%')

for c in ('2', '16'):
    try: t = open(f'{B}/stat_pkdsc{c}.txt').read()
    except OSError: continue
    def ev2(name):
        m2 = re.search(r'([\d,]+)\s+' + re.escape(name), t); return float(m2.group(1).replace(',', '')) if m2 else float('nan')
    core = 'cpu_core' if c == '2' else 'cpu_atom'; l2 = 'mem_load_retired.l2_miss' if c == '2' else 'mem_load_uops_retired.l2_miss'
    cy, ins, m2, ll = ev2(f'{core}/cycles/u'), ev2(f'{core}/instructions/u'), ev2(f'{core}/{l2}/u'), ev2(f'{core}/longest_lat_cache.miss/u')
    print(f'  single-core best5 cpu{c}: IPC {ins/cy:.2f}, L2 miss/kinstr {1000*m2/ins:.3f}, LLC miss/kinstr {1000*ll/ins:.3f}')
