---
title: "Inspector Console Methods Pending Verification — 2026-10-13"
description: "Pending verification notes for native inspector console count, timer, groupEnd, and clear method records on 2026-10-13."
---

# Inspector Console Methods Pending Verification — 2026-10-13

Console count/timer/groupEnd/clear implementation is preserved at [889a44b6a](https://github.com/home-lang/home/commit/889a44b6a) on the recovery branch. Runtime source remains unverified and has not replaced the last verified main checkpoint. The native subclass reads canonical SDK records; assertions cover native counter resets, timeLog object handles, timeEnd and disabled/enabled state.

Validation has encountered real shared-resource failures: a corrected reference API compile error, disk admission/critical-floor stops, stale generated-file records after obsolete cache cleanup (subsequently invalidated), and eight consecutive memory measurement failures. No limits were relaxed and no failed run receives pass credit. A controlled zombie/live footprint probe succeeds, so zombie handling was not changed. Added failure diagnostics preserve the existing memory ceiling, probe deadline and failure limit; stalled-probe cleanup and footprint parser controls pass.

The current retry is queued behind a confirmed live compiler regression suite, retaining its original process handle. Complete console schema, inspector/VM lifetime ownership and full Bun corpus acceptance remain open under #888/#428/#885/#66. Earlier comparison evidence on main remains [c2186df64](https://github.com/home-lang/home/blob/c2186df64/docs/docs/bun-port-evidence/2026-10-13-inspector-console-methods-investigation/manifest.json).
