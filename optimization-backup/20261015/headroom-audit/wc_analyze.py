import sys
f = sys.argv[1] if len(sys.argv) > 1 else '/puffertank/experiments/nethack-headroom-20261015/wc_census_rot16.txt'
A = 128 * 20480
d = {}; cyc = {}
for line in open(f):
    w = line.split()
    if w[0] == 'CYC': cyc = dict(zip(w[1::2], map(int, w[2::2])))
    elif len(w) == 2 and w[0].startswith('wc_'): d[w[0][3:]] = int(w[1])
ps = lambda k: d[k] / A
pc = lambda a, b: 100 * d[a] / max(1, d[b])
print(f"turns/step {ps('turns'):.2f}")
print(f"movemon passes/step {ps('mm_pass'):.2f}  visits/pass {d['mm_visit']/d['mm_pass']:.1f}  acted/pass {d['mm_act']/d['mm_pass']:.2f}  "
      f"slow-skip {pc('mm_slow','mm_visit'):.1f}%  dead-skip {pc('mm_dead','mm_visit'):.1f}%  passes with nobody acting {pc('mm_noact_pass','mm_pass'):.1f}%")
print(f"dmonsfree calls/step {ps('df_call'):.2f}  walk/call {d['df_walk']/d['df_call']:.1f}  effective {pc('df_eff','df_call'):.2f}%")
print(f"mcalcdistress turns {d['md_call']}  monsters/turn {d['md_walk']/d['md_call']:.1f}  changed {pc('md_changed','md_walk'):.1f}%  immobile {pc('md_immobile','md_walk'):.1f}%  draws/turn {d['md_draws']/d['md_call']:.2f}")
print(f"mcalcmove calls/step {ps('mc_call'):.1f}")
print(f"find_offensive calls/step {ps('fo_call'):.2f}  early-false {pc('fo_early','fo_call'):.1f}%  no-inventory {pc('fo_noinv','fo_call'):.1f}%  true {pc('fo_true','fo_call'):.2f}%  draws/call {d['fo_draws']/max(1,d['fo_call']):.3f}")
print(f"weight_cap calls/step {ps('wc_call'):.2f}  same-as-last {pc('wc_same','wc_call'):.2f}%")
print(f"newsym calls/step {ps('ns_call'):.1f}  effective {pc('ns_eff','ns_call'):.1f}%   far-newsym calls/step {ps('nf_call'):.1f}  full {pc('nf_full','nf_call'):.1f}%")
print(f"flush_screen calls/step {ps('fl_call'):.2f}  early {pc('fl_early','fl_call'):.1f}%  empty {pc('fl_empty','fl_call'):.1f}%  bot {pc('fl_bot','fl_call'):.1f}%  cells/flush {d['fl_cells']/max(1,d['fl_call']-d['fl_early']):.1f}")
print(f"dosearch0 calls/step {ps('ds_call'):.2f}  no-draw {pc('ds_nodraw','ds_call'):.1f}%  no-draw-no-change {pc('ds_nochange','ds_call'):.1f}%")
print(f"nh_timeout calls/step {ps('to_call'):.2f}")
if cyc:
    tot = cyc['step']
    for k in ['movemon', 'dochugw', 'mcalcdistress', 'vision', 'newsym', 'flush', 'timeout', 'dosearch', 'domove', 'mattacku']:
        print(f"  CYC {k:14s} {100*cyc[k]/tot:6.2f}%  {cyc[k]/A:8.0f} tsc/step")
    print(f"  CYC movemon minus dochugw {100*(cyc['movemon']-cyc['dochugw'])/tot:6.2f}%")
