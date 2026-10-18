# box-step ledger: per-subsystem instructions (callgrind, self cost per symbol) and cycles / mispredicts (perf script dump)
# usage: ledger.py <callgrind.out> <steps> [perf script.txt] [--symbols N]
import re, sys, subprocess, collections
SUB = [  # (subsystem, regex on the symbol name), first match wins
    ('S1 monster turn', r'^(m_move_fast|dochug_fast|dochug|m_move|mfndpos_masked|mfndpos|movemon|dog_move|dog_goal|dog_eat|droppables|find_offensive|find_defensive|find_misc|use_offensive|use_defensive|use_misc|select_rwep|select_hwep|can_carry|mpickstuff|mpickobj|mt2_\w+|nh_mt2_\w+|set_apparxy|curr_mon_load|max_mon_load|onscary|m_cansee|mon_wield_item|monmove\w*|m_respond|disturb|dochugw|distfleeck|mattacku|mattackm|thrwmu|monmulti|m_throw|lined_up|linedup|m_lined_up|mhitu\w*|hitmu|mdamagem|passivemm|monnear|mon_track_\w+|gettrack|nh_fobj_next|mt2_box_objects|searches_for_item|nh_objcat\w*|can_ooze|cant_squeeze_thru|worm_\w+|m_digweapon_check|mdig_tunnel|inhishop|shk_move|gd_move|pri_move|move_special|nh_mover_\w+|place_monster|remove_monster|mon_regen|tactics|wakeup|m_canseeu|monstone|monster_nearby|dmonsfree|mcalcmove_\w+|nh_newsym_moved\w*|mintrap|minliquid)(\.|$|\')'),
    ('S1 upkeep + moveloop', r'^(mcalcdistress|mcalcmove|were_change|decide_to_shapeshift|moveloop)(\.|$|\')'),
    ('RNG', r'^(isaac64_\w+|rn2|rnd|rnl|rne|rnz|d|rn2_on_display_rng|nhl_random\w*)(\.|$|\')'),
    ('vision', r'^(vision_recalc|view_from|right_side|left_side|clear_path|do_light_sources|nh_vcs2_\w+|couldsee|block_point|unblock_point|recalc_mapseen|get_unused_cs)(\.|$|\')'),
    ('display', r'^(newsym|flush_screen|show_glyph|map_location|map_background|map_object|map_trap|display_monster|display_self|back_to_glyph|glyph_at|feel_location|see_monsters|newsym_force|nh_display_\w+|mapglyph|curs_on_u|bot|botl\w*|bot_via_windowport|status_\w+|docrt|tmp_at|canspotmon|show_mon_or_warn|_map_location)(\.|$|\')'),
    ('obs (engine side)', r'^(nethack_rl::NetHackRL::\w+.*|nle_\w+|maybe_true_glyph|shuffled_glyph|nle_copy_glyph_rows|nle_rl_\w+|update_blstats.*)$'),
    ('packer (harness)', r'^(nethack_\w+|puf_\w+|nh_expand_bits)(\.|$|\')'),
    ('hero turn', r'^(rhack|domove|domove_core|test_move|lookaround|dosearch0|dosearch|pickup|pickup_object|look_here|spoteffects|u_on_newpos|domove_\w+|getobj|use_\w+|doeat|doapply|dothrow|throwit|dokick|dopray|doengrave|dowear|dotakeoff|doread|dozap|dowield|attack|hmon\w*|known_hitum|find_roll_to_hit|move_into_trap|interrupt_occupation|lookaround|in_rooms|inside_shop|u_entered_shop|invent\w*|addinv\w*|freeinv|weight_cap|inv_weight|calc_capacity|near_capacity|encumber_msg|check_leash|nomul|unmul|stop_occupation|set_occupation|reset_occupations|dopickup|dodown|doup|goto_level|domulti|parse|readchar|rhack\w*)(\.|$|\')'),
    ('timeouts / once per turn', r'^(nh_timeout|run_timers|u_wipe_engr|wipe_engr_at|exerchk|exercise|regen_hp|regen_pw|u_slow_down|dosounds|stop_timer|start_timer|hide_monst|age_spells|check_special_room|clear_splitobjs|allmain\w*)(\.|$|\')'),
    ('messages', r'^(vpline|pline|You|Your|Norep|tty_\w+|topl\w*|more|update_topl|putstr|xwaitforspace|remember_topl|msghistory\w*|genl_\w+|custompline|Sprintf|vsprintf|sprintf|__vsnprintf\w*|__printf\w*|strcpy|strcat|strlen|__strlen\w*|__strcpy\w*|__memcpy\w*|__memset\w*|__memmove\w*|memcpy|memset)(\.|$|\')'),
    ('harness loop', r'^(step_game|worker|jump_fcontext|make_fcontext|ontop_fcontext|replay_\w+|sched_\w+|main)(\.|$|\')'),
]
COMP = [(n, re.compile(r)) for n, r in SUB]
def sub_of(sym):
    s = sym.split('(')[0] if not sym.startswith('nethack_rl::') else sym
    for n, r in COMP:
        if r.search(s): return n
    return 'other'
cg, steps = sys.argv[1], float(sys.argv[2])
out = subprocess.run(['callgrind_annotate', '--inclusive=no', cg], capture_output=True, text=True).stdout
I = collections.Counter(); tot = 0
for l in out.split('\n'):
    m = re.match(r'\s*([\d,]+) \([ \d.]+%\)\s+(\S+?):(\S.*?)(?: \[.*\])?$', l)
    if not m: continue
    v = int(m.group(1).replace(',', '')); sym = re.sub(r"'\d+$", '', m.group(3).strip())
    if m.group(2) == 'PROGRAM TOTALS': continue
    I[sym] += v
m = re.search(r'([\d,]+) \([ \d.]+%\)\s+PROGRAM TOTALS', out); tot = int(m.group(1).replace(',', ''))
C = collections.Counter(); M = collections.Counter(); ctot = mtot = 0; PS = {}
if len(sys.argv) > 3 and not sys.argv[3].startswith('--'):
    for l in open(sys.argv[3], errors='replace'):
        mm = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(.+?)\s+\((\S+)\)\s*$', l)
        if not mm: continue
        per, ev, sym = int(mm.group(1)), mm.group(2), re.sub(r'\+0x[0-9a-f]+$', '', mm.group(3))
        if 'cycles' in ev: C[sym] += per; ctot += per
        elif 'misp' in ev: M[sym] += per; mtot += per
S = collections.defaultdict(lambda: [0, 0, 0]); byS = collections.defaultdict(list)
for sym, v in I.items(): S[sub_of(sym)][0] += v; byS[sub_of(sym)].append((v, sym))
for sym, v in C.items(): S[sub_of(sym)][1] += v
for sym, v in M.items(): S[sub_of(sym)][2] += v
print(f'{"subsystem":26s} {"instr/step":>11s} {"instr%":>7s} {"cycles%":>8s} {"misp%":>7s}')
for n, (i, c, mi) in sorted(S.items(), key=lambda kv: -(kv[1][1] or kv[1][0])):
    print(f'{n:26s} {i/steps:11,.0f} {100*i/tot:7.2f} {100*c/max(ctot,1):8.2f} {100*mi/max(mtot,1):7.2f}')
print(f'{"TOTAL":26s} {tot/steps:11,.0f}')
k = int(sys.argv[sys.argv.index('--symbols') + 1]) if '--symbols' in sys.argv else 0
if k:
    for n in sorted(byS, key=lambda n: -S[n][0]):
        print(f'\n[{n}]')
        for v, sym in sorted(byS[n], reverse=True)[:k]:
            print(f'  {v/steps:9,.0f} instr/step  {100*C.get(sym,0)/max(ctot,1):6.2f}% cyc  {100*M.get(sym,0)/max(mtot,1):6.2f}% misp  {sym[:90]}')
