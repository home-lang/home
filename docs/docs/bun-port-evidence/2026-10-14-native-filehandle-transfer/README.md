---
description: "Verification evidence archive (2026-10-14-native-filehandle-transfer): Native FileHandle structured-clone transfer."
---

# Native FileHandle structured-clone transfer

Source `988badf238c5a1a3ad55c61f429a1bae5202d039` replaces the workerData public-string marker/graph-rewriting path with native structured-clone FileHandle branding and transfer tickets. Successful serialization moves native descriptor ownership; failures retain senders. Serialized-value destruction and receive-scope cleanup close dropped or unreferenced descriptors. Receiver construction adopts once and preserves aliases through arrays, cycles, Maps and Sets. The same native codec serves workerData, MessagePort messages and structuredClone transfers. SDK class/global-object layouts are unchanged; the owned native FileHandle cell traces its wrapper, validator and flag.

FileHandle promise I/O retains Node's observable public fd behavior. Streams delegate to FileHandle methods for reference counting, overrides and I/O. Native descriptor access governs ownership/close and stream metadata, including after transfer and with an overridden public fd. Ordinary marker-shaped user data remains ordinary data.

Build: 56/56. Both Node and Home maintained controls pass transfer identity, receiver I/O, serialization rollback, duplicate/in-use rejection, direct cloning, MessagePort transport, queued-message discard, public-fd semantics, unused transfer-list entries and early worker termination. All 21 unchanged FileHandle originals and independent validators pass with no skips, including the previously crashing worker-read original. The final broader 119-file unchanged filesystem batch returned one: 390 passing cases and 105 process checks, with three failed fs.test.ts cases, 36 original case skips and three complete-file skips. A separate unchanged complete-file recheck produced 260 passes, seven skips and two synchronous recursive readdir x100 deadline failures. The initial fd-count failure did not recur. These failures, host resource-probe deadline logs and the original iterations/deadlines are retained; cause and performance/ownership acceptance remain open in [#896](https://github.com/home-lang/home/issues/896). These failures are not converted into pass credit. Affected owned build-generation/ABI/FS checks and Pickier pass.

This is a bounded Darwin arm64 checkpoint, not full Bun-suite/all-platform acceptance. Original platform/case skips remain gaps, and the unchanged Temporal original still lacks its pinned common.hasTemporal export. [#895](https://github.com/home-lang/home/issues/895) tracks native handoff/lifecycle acceptance; [#66](https://github.com/home-lang/home/issues/66) retains full suite and independent-build acceptance.

Deterministic gzip artifacts retain successful runs and failed development experiments. The manifest hashes uncompressed bytes; committed Git blobs are independently decompressed and audited before publication.
