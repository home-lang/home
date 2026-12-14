---
description: "Verification evidence archive (2026-10-13-fetch-cancellation-terminal): Native fetch cancellation and terminal timing — 2026-10-13."
---

# Native fetch cancellation and terminal timing — 2026-10-13

Explicit cancellation of an unread native stream now invokes its existing source cancellation without starting or pulling it. Response cancellation terminates the underlying HTTP request rather than treating it as finalizer abandonment. The HTTP result captures the actual failed/aborted terminal transition; an aborted response with measured headers publishes its resource timing once. Signal abort and unread cancellation both retain real response phases and received byte counts.

The withheld-body baseline recorded Node timing entries for cancellation and abort, and no Home entries. The first native repair enabled abort timing but left unread cancellation failing because the lazy stream skipped its source. Both the failed control and diagnostic remain archived. The combined source fixes that missing path. The normal Debug build completed 56/56 steps. The entire published main tree is identical to the normally rebuilt and validated recovery tree; source and installed executable hashes match. An additional integration build is queued behind a confirmed live machine validation job and receives no completion credit in this checkpoint. All six focused controls, 31 native groups in total, seven Node and seven Home realm controls, 14 ABI tests/453 assertions and 32 report-validator tests pass. Twenty unchanged originals retain 53 passed cases, one failed expectation and 17 process checks, with zero skips/TODOs/filters/retries. All 64 report outcomes match prior expected counts/errors/exits, including twelve negatives. Lint, formatting and documentation paths pass. The original 20ms timing assertion is unchanged.

Context creation timing and retirement cleanup from the pending inspector increment are also covered by this integration. Prior successful source checks and the merged-main fetch failure remain in [the investigation checkpoint](../2026-10-13-inspector-merged-investigation/README.md). A passing diagnostic does not erase that earlier failure.

Full resource-timing protocol/body-size acceptance remains [#873](https://github.com/home-lang/home/issues/873). Node's unread decoded-size policy differs from Home's measured decoded bytes and remains explicitly uncredited. General VM collection, inspector console events, controller roots and complete backend/retirement/teardown remain open in [#885](https://github.com/home-lang/home/issues/885), [#888](https://github.com/home-lang/home/issues/888) and [#428](https://github.com/home-lang/home/issues/428). Original expectation #886 and all-platform/full-suite parity remain open in [#66](https://github.com/home-lang/home/issues/66).

The [manifest](./manifest.json) records exact source/executable identities, retained failures and each raw artifact's uncompressed bytes and SHA-256.
