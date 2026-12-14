---
description: "Verification evidence archive (2026-10-13-vm-module-corpus): Native VM module corpus and code-generation options."
---

# Native VM module corpus and code-generation options

This checkpoint follows #66, #885 and #889. It tests unchanged files from Bun commit `4982b91e3702094330f3be3883354c52b8c01323` through Home's native corpus runner on macOS arm64. Original source hashes and launch flags are preserved in the raw reports.

The baseline executable (`226aeb563f7a01309cdedc836e04bd23d31cbc0714025e3bdb5380d13b23cf14`) completed 24 selected original files: 23 passed and `test-vm-codegen.js` failed. The aggregate reports recorded 14 passing test cases and 18 passing process checks, with one failed file process and no skips, TODOs, filtering or retries. Process checks are reported separately from registered test cases.

The failure was a native context-option parser error: undefined `strings` or `wasm` properties were treated as invalid booleans instead of using their enabled defaults. A Node v26.10.0 comparison also showed that both property getters must run before value validation, so a throwing `wasm` getter takes precedence over an invalid strings value. The owned native parser now applies both defaults and preserves that getter exception. Its exception exits return an engaged optional result: the previous empty optional incorrectly signalled success to callers while a getter exception was pending, allowing realm allocation to trap. The first-build crash frames and failed focused results are retained.

The callback-lifetime investigation is diagnostic evidence, not a collection acceptance gate. Node and Home both retained scripts/modules captured by their own dynamic-import callbacks after the same collection schedule, and both successfully invoked an escaped function's callback. That result does not justify weakening callback ownership. The unchanged script-fetcher leak test, which drops owners without capturing them in callbacks, passed in the baseline batch.

Raw artifacts are stored as deterministic gzip files. The manifest records each uncompressed SHA-256 and byte count. The original failed report and pre-fix Node/Home comparisons remain included. This selected corpus does not establish full Bun suite parity, other-platform acceptance or an independently built runtime.

The completed implementation checkpoint `1abfe1aeea448a5557e49697ba11758758a8def1` and merged checkpoint `f08bd50d7` each passed the 56-step native build, all 24 unchanged files, and five focused commands. The final corpus reports contain 14 passing test cases and 19 passing process checks, with no failed files, skips, TODOs, filtering or retries. The focused commands cover Node/Home VM memory and context-option semantics, Home context collection, Home inspector console behavior, and the Home option-result comparison. The normalized comparison agrees with Node on return values, error names/codes and getter exception identity; complete error messages remain visible in the raw logs. Pickier and the whitespace check passed.

The merged executable identity is recorded in `manifest.json`, together with source hashes, original Git-object identities, both successful validation phases, the intermediate focused failures and all compressed artifact identities. Runtime tests used the 3,840 MB guard; compilation used the 8,192 MB guard. The shared-volume admission thresholds and per-command deadlines were preserved.
