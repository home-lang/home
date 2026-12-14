---
title: "Inspector Buffered Console Investigation — 2026-10-13"
description: "Investigation of native inspector buffered console replay, stack capture, and VM realm retention after clear on 2026-10-13."
---

# Inspector Buffered Console Investigation — 2026-10-13

The expanded native console build at [4af40d6e7](https://github.com/home-lang/home/commit/4af40d6e7) completed 56/56 steps. Node and Home pass the maintained console method assertions, including real counter/reset values, typed timer object handles, groupEnd/clear arguments and attachment versus Runtime.disable behavior. Native SDK history now replays actual buffered records with captured stacks and per-session delivery.

The broader lifecycle acceptance remains failed: Node replays a buffered timeLog object and collects its VM realm after clearing console entries and the remote object group; Home replays/inspects that object successfully but retains the realm after clearing. The failed assertion is unchanged. A connected heap snapshot shows native strong roots, and a temporary native probe is tracing buffer counts and controller detach; its 56/56 build is complete but runtime audit is queued behind a confirmed live job. No full inspector/lifetime or full-suite pass credit is claimed; main remains the verified checkpoint.

Two earlier new oracle assumptions failed on Node and are preserved: owner and VM consoles have different pre-attachment inspector state, and Node legitimately retains the unobserved timer object in its replay buffer until clearing. Corrected maintained controls pass on Node; Home's remaining clear/collection failure is separate. #66/#888/#885/#428 remain open.
