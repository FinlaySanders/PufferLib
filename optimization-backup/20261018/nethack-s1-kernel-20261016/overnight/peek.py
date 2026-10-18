import sys
exec(open(sys.argv[1] + '/lines2.py').read().split("for ev in ('l3', 'l2'):")[0])
import re
T = sum(A['l3'].values()); by = collections.Counter()
for k, v in A['l3'].items(): by[L.get(k, f'{k[1]} [{k[0]}]')] += v
for t, v in by.most_common(400):
    if 'basic_string' in t: print(f'{100*v/T:5.2f}% STRING: ' + ' <- '.join(f.split('(')[0] + '(' + f.split('(')[1][:40] for f in t.split(' <- ')[:8]))
other = [(t, v) for t, v in by.most_common(400) if not re.search(r'replay_sched|step_game|worker|basic_string|string_fortified|strlen|strcmp|strcpy|strcat|strstr|Sprintf|xname|doname|topl|fill_obs|update_inventory|nobj|nexthere|g_at|sortloot|getobj|curr_mon_load|mt2_box|nh_fobj|remove_object|hideunder|OBJ_AT|can_carry|autopick|select_rwep|objcat|shuffled_glyph|maybe_true_glyph|invent\.c|mkobj\.c|isaac64|rnd\.c|vision\.c|vcs2|left_side|right_side|clear_path|couldsee|display\.c|newsym|mapglyph|map_location|flush_screen|levl|TYP_AT|isok|is_pool|IS_DOOR|monmove\.c|mon\.c|movemon|m_move|dochug|mfndpos|move_obj_at|movement_masks|worm|mcalc|dog|nethack\.h|pack_obs|compute_mask|tile_claim|ray_target|getch|readchar|rhack|nhgetch|winrl\.cc:7|clear_nhwindow|tty', t)]
print('--- top "other":')
for t, v in other[:14]: print(f'{100*v/T:5.2f}%  {t[:160]}')
