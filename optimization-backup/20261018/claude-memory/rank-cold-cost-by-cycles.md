---
name: rank-cold-cost-by-cycles
description: Cache-miss counts mislead as a cost map; rank engine targets by extra cycles per step (cold vs warm round trip)
metadata:
  type: feedback
---
2026-10-18: an L3-miss-share map said the NLE inventory vector destruction was 7.3% of cold misses; removing it (exact) gave +0.7% trainer /
+0.15% box vs a predicted +4-5%. Contiguous streaming misses overlap; pointer-chasing walks are what stall. The cycle-delta map
(cycles/step at mock rt450 minus rt0, per source line via a -g twin + llvm-symbolizer) ranked it at 1.4%.
**Why:** a wrong cost map produced a confident wrong prediction.
**How to apply:** rank engine coldness targets by cycles per step at the cold round trip minus warm, not by miss counts; binutils addr2line
fails on the LTO twin, use llvm-symbolizer. See [[nethack-2x-program]], [[optimisation-loop-method]].
