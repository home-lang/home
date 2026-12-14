---
description: "Verification evidence archive (2026-10-15-native-path-unicode-case): Native Windows Unicode path comparison."
---

# Native Windows Unicode path comparison

Source `c2e235434db14b4c4a8d610ad0f2d34f7f7cc891` ports the Unicode comparisons tracked in #899. Home's owned native path unit calls JavaScriptCore's locale-independent lowercase converter through a private BunString bridge. The caller owns and releases its StringImpl result; SDK class/global layouts and header guards remain unchanged. Native relative paths compare the lowercased strings, preserve destination spelling, and use Node's component algorithm when lowercase changes code-unit length. Resolve/device comparisons share the Unicode-aware comparison. ASCII comparisons retain their direct path, and POSIX comparisons remain case-sensitive.

The final native build passes 56/56 steps. All 464 new comparisons against actual Node v26.10.0 pass, including Latin, Greek, Cyrillic, Turkish expansion, contextual sigma, sharp S, supplementary Deseret, UNC shares, drive roots, original spelling, lone surrogates, retained GC and long expanding paths. The earlier 2,601 code-unit comparisons also pass under the new executable. Installed Bun 1.4.2 remains an independent baseline and fails the Unicode comparison control; it is not a rebuilt pinned-source reference.

The fresh unchanged 157-file path/filesystem/FileHandle batch passes all independent report validators: 396 passing cases, 142 successful process checks, zero failures, 37 case skips and three skipped files. The native Dirent encoding/concurrency control passes with the APFS invalid-filename limitation retained. The corpus audit verifies all 12,996 entries and the explicit adopted upstream TLS fixture revision. Pickier and Zig formatting checks pass.

The full ABI/bundler run reports 154 passes and one source-provenance assertion failure: its original exact Path.cpp body omitted the newly linked private helper. That assertion now verifies the complete helper plus the complete original Path.cpp body; its unchanged surrounding layout/ownership guards remain active. The repaired case passes independently with 636 assertions, and native ABI checks pass 10 tests/58 assertions. The initial failure and separately selected rerun are retained, without treating the 144 filtered guard cases as new passes.

[#899](https://github.com/home-lang/home/issues/899) retains actual Windows execution and cross-platform acceptance. [#898](https://github.com/home-lang/home/issues/898) retains drive-environment and rebuilt pinned-reference acceptance. [#66](https://github.com/home-lang/home/issues/66) remains the entire feature/suite/all-platform objective. These host results do not prove the full objective, and skips receive no passing credit.

The manifest identifies source/executable hashes and deterministic gzip artifacts with uncompressed-byte hashes. Committed Git blobs are independently verified before publication. Original corpus bytes, assertions, deadlines and admission rules remain unchanged. A separate extension-coercion Node probe is recorded as investigation; its queued Home run is not included as completed evidence.
