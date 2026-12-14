---
description: "Verification evidence archive (2026-10-15-native-path-code-units): Native path code units and evaluation order."
---

# Native path code units and evaluation order

Source `c9347d9dbf115045d4734f6dac4f442167822251` repairs #898 in owned native Zig. JavaScript UTF-16 strings now reach the generic path algorithms without lossy UTF-8 conversion. Mixed arguments widen Latin1 code units, and results preserve lone high/low and paired surrogates across basename, dirname, extname, join, normalize, parse, format, relative, resolve, and Windows namespace conversion. Filesystem byte encoding remains in filesystem adapters. Previously unused UTF-16 branches now use generic overlap-safe copies and a working CWD converter. Parsed result fields remain rooted during allocation.

Native format follows JavaScript short-circuit getter order, raw root identity, coercions, and direct base returns. Windows resolve stops reading earlier arguments once an absolute device has resolved the result. Native class/global layouts and linked SDK headers are unchanged.

Final native build: 56/56 steps. The maintained control passes all 2,601 comparisons against actual Node v26.10.0, covering POSIX and Windows path behavior, mixed encodings, lone/paired surrogates, long inputs, getters, coercions, validation order, changing roots, retained parses, and collection. The fresh 157-file unchanged path/filesystem/FileHandle batch reports 396 passing cases, 142 successful process checks, zero failures, 37 skipped cases, and three skipped files; all reports pass independent validators. The Dirent encoding/concurrency control passes with its APFS invalid-filename limitation retained. ABI checks pass 10 tests/58 assertions; Pickier passes. The corpus audit verifies all 12,996 entries, including the explicit adopted upstream TLS fixture revision.

Installed Bun 1.4.2 is a separate baseline binary, not a rebuilt pinned-source executable. It differs from Node on 823 rows of the control. Earlier compile failures, the control's initial JSON undefined representation defect, and the Windows resolve validation mismatch remain in raw evidence. No failed attempt or skip receives passing credit.

A separate actual probe reproduces six Unicode lowercase comparison gaps in Windows relative paths (Latin, Greek, Cyrillic, Turkish expansion, sigma, and supplementary Deseret). Node returns an empty relative path; Home and installed Bun return a traversal path. [#899](https://github.com/home-lang/home/issues/899) tracks this next native repair. [#898](https://github.com/home-lang/home/issues/898) retains actual Windows/drive-environment and rebuilt pinned-reference acceptance. [#897](https://github.com/home-lang/home/issues/897) retains raw Linux directory bytes and platform/lifecycle acceptance. [#66](https://github.com/home-lang/home/issues/66) remains the full feature/suite/all-platform objective.

The manifest identifies source/executable hashes, final counts, and deterministic gzip artifacts with uncompressed-byte hashes. Committed Git blobs are independently verified before publication. Original sources, assertions, deadlines, and corpus admission rules remain unchanged.
