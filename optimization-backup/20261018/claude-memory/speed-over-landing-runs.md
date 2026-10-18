---
name: speed-over-landing-runs
description: user wants overnight/autonomous time spent on making the engine faster, not on 1B landing seeds
metadata:
  type: feedback
---
Don't queue 1B-step live seeds (landing prerequisite) on my own; spend autonomous time on speed. 2026-10-16 23:05 user: "We
don't want a 1B run, just focus on making things fast, for example I want an optimal monster kernel."

**Why:** the user values engine speed work; landing runs cost an hour of machine time for no speed.
**How to apply:** exactness gates (replay + live gate, [[nethack-2x-program]]) still apply to every change; only the 1B landing
seed is dropped unless the user asks to land.
