# markdown table of a series of gold profiles: per phase instructions per fast move (callgrind) and mispredicts per step (perf rec1)
import json, sys
K = '/puffertank/experiments/nethack-s1-kernel-20261016/gold'; tags = sys.argv[1:]
J = {t: json.load(open(f'{K}/{t}/score.json')) for t in tags}
phases = list(J[tags[0]]['phases'])
print('| phase | ' + ' | '.join(f'{t} instr' for t in tags) + ' | ' + ' | '.join(f'{t} misp' for t in tags) + ' |')
print('|---|' + '---:|' * (2 * len(tags)))
tot = {t: [0, 0] for t in tags}
for ph in phases:
    row = [ph]
    for t in tags:
        v = J[t]['phases'].get(ph, {}); row.append(f"{v.get('ins', 0):.0f}"); tot[t][0] += v.get('ins', 0)
    for t in tags:
        v = J[t]['phases'].get(ph, {}); m = v.get('misp'); row.append('-' if m is None else f'{m:.0f}'); tot[t][1] += m or 0
    print('| ' + ' | '.join(row) + ' |')
print('| **S1 total** | ' + ' | '.join(f'**{tot[t][0]:.0f}**' for t in tags) + ' | ' + ' | '.join(f"**{tot[t][1]:.0f}**" if 'misp' in J[t]['phases'][phases[0]] else '-' for t in tags) + ' |')
print('| whole-step misp (rec1) | ' + ' | '.join('' for t in tags) + ' | ' + ' | '.join(f"{J[t].get('step', {}).get('misp', 0):.0f}" if J[t].get('step', {}).get('misp') else '-' for t in tags) + ' |')
print('| precise (PEBS) misp, whole step | ' + ' | '.join('' for t in tags) + ' | ' + ' | '.join(f"{J[t]['precise_total']:.0f}" if J[t].get('precise_total') else '-' for t in tags) + ' |')
