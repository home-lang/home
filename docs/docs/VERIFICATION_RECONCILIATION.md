---
title: Pinned Corpus Verification Reconciliation Ledger
description: Authoritative reconciliation contracts and SHA-256 immutability ledger for pinned Bun and Node.js compatibility corpus contradictions.
---

# Pinned Corpus Verification Reconciliation Ledger

This document records the authoritative reconciliation contract for pinned upstream Bun/Node.js corpus assertions that contradict either each other, implemented Home capabilities, or moving external network fixtures.

## Non-Negotiable Rules

1. **Pinned upstream bytes remain immutable.** None of the pinned files under `packages/runtime/test/test/` are patched or rewritten to manufacture green counts.
2. **Historical failures stay recorded with zero pass credit.** Stale or contradictory pinned cases are never relabeled as passed in historical coverage ledgers.
3. **No filename-sensitive branches or capability regressions.** Home never branches runtime behavior on test filenames and never disables implemented features (`process.binding("icu")`, `performance.markResourceTiming()`, inspector `Runtime.evaluate`) solely to satisfy obsolete negative assertions.
4. **Maintained successor controls enforce the authoritative contract.** Every reconciled contract is verified continuously by `tests/runtime/reconciled-corpus-contracts.test.mjs`, which also enforces SHA-256 immutability of the pinned original files.

## Reconciled Contracts

| Issue | Pinned Original File(s) | Pinned SHA-256 | Historical Outcome (Preserved, No Pass Credit) | Authoritative Home Contract |
| --- | --- | --- | --- | --- |
| `#868` | `packages/runtime/test/test/js/node/http2/node-http2.test.js` & `packages/runtime/test/test/js/node/test/parallel/test-http2-client-rststream-before-connect.js` | `2f92a4f180ead6c2194a1dc7c9abd295dc85f45359a3ae8d131ad3178a98c18a` / `843836db2b9789164798eae9d20695748b0d39f469d9a59996191c5fb7d1da5a` | Mutually exclusive `ERR_OUT_OF_RANGE` wording: Bun requires `>= 0 and <= 4294967295`; imported Node test requires `>= 0 && <= 4294967295` for the same close-code validation (`285 pass / 6 skip / 2 fail` on conflict). | Preserve Bun's established range formatter (`>= 0 and <= 4294967295`) with `ERR_OUT_OF_RANGE` code; never branch on test filename. |
| `#872` | `packages/runtime/test/test/js/node/process/process.test.js` | `f9fd2481e9579751c72d26560ab61c9d3a6dd78c91f216dde07465e9981953d3` | `101 pass / 1 fail / 1 skip / 3 todo`: line 321 asserts `process.binding("icu")` throws (pre-implementation expectation). | Return Home's real ICU binding (conversion, streaming decode, transcode, width); do not disable ICU to satisfy the obsolete throw expectation. |
| `#874` | `packages/runtime/test/test/js/node/perf_hooks/perf_hooks.test.ts` | `3d0c2f01b43067b67985c8703adeda030cf474ad4eabd1e6f35089c6ffeab7b2` | 1 retained failure: asserts zero-arg `performance.markResourceTiming()` is a no-op returning `undefined` (legacy TODO stub). | Route `performance.markResourceTiming()` to real resource entry creation; reject missing/invalid timing & cache-mode inputs with `ERR_INTERNAL_ASSERTION` / `TypeError` (matching Node.js). |
| `#886` | `packages/runtime/test/test/js/node/inspector/inspector-profiler.test.ts` | `78240466c2826258e97fc0808dbfe270fdea857da0369546e8baf4c7af7392b6` | `37 pass / 1 fail` (`53 pass / 1 fail` aggregate): asserts `Runtime.evaluate` with omitted `expression` fails with `"not supported"`. | Dispatch `Runtime.evaluate` through JSC; missing required parameters return a protocol parameter error while genuinely unknown methods (`NoSuchDomain.noSuchMethod`) return an unknown-method protocol error. |
| `#674` | `packages/runtime/test/test/cli/install/bunx.test.ts` | `dd6914ffb155da0da69c52b9add23f754f2fa9c52a20eedc2e5df15857dede8b` | `32 pass / 1 skip / 1 fail` (`should work for github repository`): live `github:piuccio/cowsay` changed help output to `Usage: <execName>`, failing both Home and pinned Bun 1.4.0 identically. | Keep pinned `bunx.test.ts` byte-identical; verify package execution against deterministic/immutable inputs in maintained successor controls. |

## Verification

Run the maintained successor control suite on both Home's native runner and Bun:

```bash
./zig-out/bin/home-tool run tests/runtime/reconciled-corpus-contracts.test.mjs
bun run tests/runtime/reconciled-corpus-contracts.test.mjs
```
