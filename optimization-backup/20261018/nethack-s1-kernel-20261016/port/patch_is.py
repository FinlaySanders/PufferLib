"""is: fill_obs() copies the inventory strings only when update_inventory_method() rebuilt them or the buffer moved (the same
stable-buffer contract as the dirty glyph rows). The strings themselves are still built at every inventory change: doname() sets
object knowledge flags, so building them is part of the game; the per-step copy is not."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'win/rl/winrl.cc'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('''    const uint8_t *last_specials_buf_ = nullptr;
''', '''    const uint8_t *last_specials_buf_ = nullptr;
    const void *last_inv_strs_buf_ = nullptr; /* is */
    unsigned inv_gen_ = 1, inv_strs_gen_ = 0; /* is: update_inventory_method() generation */
''')
rep('''    if (obs->inv_strs && !nle_partial) {
        int i = 0;''', '''    if (obs->inv_strs && !nle_partial && (obs->inv_strs != last_inv_strs_buf_ || inv_strs_gen_ != inv_gen_)) { /* is */
        last_inv_strs_buf_ = obs->inv_strs;
        inv_strs_gen_ = inv_gen_;
        int i = 0;''')
rep('''    inventory_.clear();
''', '''    inventory_.clear();
    ++inv_gen_; /* is */
''')
p.write_text(t)
print('is applied')
