"""ns2: the far-move redraw test reads the dark-room options (flags.dark_room && iflags.use_color: game options, fixed during a
movemon() pass) from a bit of the per-pass sense word instead of two context loads per call; the "any monster sense" test
masks the sense bits only, so the new bit changes nothing else."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:60]); p.write_text(t.replace(old, new))
edit('include/display.h', '#define NH_SENSE_VALID 128', '#define NH_SENSE_DARK 256 /* ns2: flags.dark_room && iflags.use_color */\n#define NH_SENSE_VALID 128')
edit('src/display.c', '''        ) s |= NH_SENSE_SPECIAL;
    nh_display_sense = s | NH_SENSE_VALID;''', '''        ) s |= NH_SENSE_SPECIAL;
    if (flags.dark_room && iflags.use_color) s |= NH_SENSE_DARK; /* ns2 */
    nh_display_sense = s | NH_SENSE_VALID;''')
edit('src/display.c', '''    if ((s & ~NH_SENSE_VALID) && (mon = m_at(x, y)) != 0) {
        if ((s & NH_SENSE_DETECT)''', '''    if ((s & NH_SENSE_ALL) && (mon = m_at(x, y)) != 0) { /* ns2: sense bits only */
        if ((s & NH_SENSE_DETECT)''')
edit('src/display.c', '        int drk = !lev->waslit | (!!flags.dark_room & !!iflags.use_color);', '        int drk = !lev->waslit | ((s & NH_SENSE_DARK) != 0); /* ns2 */')
print('ns2 applied')
