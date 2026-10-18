"""k4 (kernel round 4, code shape): m_move_fast()'s rare destination handlers move out of line: the door/iron-bars block (doors
4.4% of fast turns) and the object-at-destination block (4.7%) become noinline helpers called behind cheap tests (destination
is a door or bars; an object lies there). Same statements, same order, same early returns: a pure refactor that shrinks the
32.6 KB hot body."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); end = t.index('\ndochug_fast(mtmp)\n', a)
# door / bars block
d0 = t.index("            /* open a door, or crash through it, if 'mtmp' can */\n", a)
d1 = t.index("\n\n            /* can_tunnel and u.uswallow: excluded */", d0)
door = t[d0:d1]
assert d1 < end and door.count('return 2;') == 3 and door.count('return 3;') == 1 and door.count('return') == 4
door_fn = '''/* k4: m_move_fast()'s door and iron-bars handling at the destination (out of line); returns the turn's early return or 0 */
static int __attribute__((noinline))
nh_mfast_door(struct monst *mtmp, struct permonst *ptr, boolean canseeit, boolean can_open, boolean can_unlock)
{
    boolean can_tunnel = 0;
''' + '\n'.join(l[8:] if l.startswith('        ') else l for l in door.split('\n')) + '''
    return 0;
}

'''
door_call = '''            { /* k4 */
                schar k4t = TYP_AT(mtmp->mx, mtmp->my);
                if (IS_DOOR(k4t) || k4t == IRONBARS) {
                    int k4r = nh_mfast_door(mtmp, ptr, canseeit, can_open, can_unlock);
                    if (k4r)
                        return k4r;
                }
            }'''
t = t[:d0] + door_call + t[d1:]
# object-at-destination block
a = t.index('\nm_move_fast(mtmp)\n'); end = t.index('\ndochug_fast(mtmp)\n', a)
o_head = '        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) {\n'
o0 = t.index(o_head, a); assert o0 < end
o1 = t.index('\n        }\n', o0) + len('\n        }\n')
blk = t[o0 + len(o_head):o1 - len('        }\n')]
assert blk.count('return 2;') == 2 and blk.count('mmoved = 3;') == 1
body = blk.replace('mmoved = 3;', '*mmoved = 3;')
obj_fn = '''/* k4: m_move_fast()'s handling of objects at the destination (out of line); returns 2 when the monster died, else 0 */
static int __attribute__((noinline))
nh_mfast_destobj(struct monst *mtmp, struct permonst *ptr, boolean setlikes, boolean likegold, boolean likegems, boolean uses_items,
                 boolean likeobjs, boolean likemagic, boolean likerock, boolean conceals, schar *mmoved)
{
''' + '\n'.join(l[8:] if l.startswith('        ') else l for l in body.rstrip('\n').split('\n')) + '''
    (void) conceals;
    return 0;
}

'''
obj_call = '''        if (nh_move_obj_at(mtmp->mx, mtmp->my) && mtmp->mcanmove) { /* k4 */
            if (nh_mfast_destobj(mtmp, ptr, setlikes, likegold, likegems, uses_items, likeobjs, likemagic, likerock, conceals, &mmoved) == 2)
                return 2;
        }
'''
t = t[:o0] + obj_call + t[o1:]
anchor = 'static int\nm_move_fast(mtmp)\nregister struct monst *mtmp;\n{'
assert t.count(anchor) == 1
t = t.replace(anchor, door_fn + obj_fn + anchor)
p.write_text(t)
print('k4 applied')
