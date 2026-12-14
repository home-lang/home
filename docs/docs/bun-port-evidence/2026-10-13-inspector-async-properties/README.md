---
description: "Verification evidence archive (2026-10-13-inspector-async-properties): Native inspector promises, descriptors and cancellation — 2026-10-13."
---

# Native inspector promises, descriptors and cancellation — 2026-10-13

Real JSC promise handles receive promise metadata and route `Runtime.awaitPromise` to their owning VM realm. Async function replies use the same native controller. Accessor-only property requests filter actual descriptors without invoking getters. Literal `objectId` fields inside user JSON remain unchanged across command arguments and by-value replies. Promise classification inspects the native value, including a control proving a user class named Promise is not classified as a promise.

Explicit session disconnect delivers completed native replies, then cancels pending Runtime commands through the protocol callback path. Node and Home have the identical cancellation trace: callback before disconnect returns, command error -32000, reconnect rejected inside that callback, and reconnect allowed afterward. GC and owner teardown do not execute JavaScript callbacks.

The normal Debug build completed 56/56 steps. Three focused async/property/payload controls passed on Node and Home, the maintained regression passed on both, and the teardown trace matched. Seven earlier realm controls also passed on each runtime. All 29 native groups, 14 ABI tests with 453 assertions, and 32 report-validator tests passed. Current-main integration completed 56/56 steps with the identical executable SHA-256 used for validation. Pickier and documentation-path checks passed; public controller/VM ABI headers remain unchanged.

Twenty byte-identical upstream files retain 53 passed cases, one failed inspector expectation and 17 passed process checks, with zero skips, TODOs, filters or retries. The collector exits zero to collect every result; the audit preserves the `unsupported method throws` failure with no pass credit. All 64 report outcomes match prior expected counts, errors and exits, including 12 negative outcomes.

This incremental port leaves controller roots, retirement, complete backend schemas, native pending-producer lifetime and full inspector acceptance open in [#888](https://github.com/home-lang/home/issues/888) and [#428](https://github.com/home-lang/home/issues/428). [#886](https://github.com/home-lang/home/issues/886) retains the unchanged upstream expectation conflict. Full Bun-suite and all-platform acceptance remain open in [#66](https://github.com/home-lang/home/issues/66).

The initial native namespace compilation error, resource guard failures, payload baseline failures and incorrect initial cancellation expectation remain in the archived evidence. None receives pass credit. Earlier realm aborts and investigation remain in [the prior checkpoint](../2026-10-13-inspector-realms/README.md). The [manifest](./manifest.json) records exact source and executable identities and each artifact's uncompressed bytes and SHA-256.
