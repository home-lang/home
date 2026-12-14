---
description: "Verification evidence archive (2026-10-14-readdir-validation): Native readdir validation."
---

# Native readdir validation

The stable native executable `d9a67421dbbf0c7407cc893e763823b28eb04ab36c42b9d9fb8b0ea136660488` validates walker source `26a428426` and the owned corpus/fixture controls from `a8be1de85`. All five owned control invocations pass: Node ALPN callback, Home ALPN callback/storage, Home fetch connection timing, and Home init entry preservation. Node and Home recursive traversal controls also pass.

The first twelve-file unchanged directory/filesystem batch had 290 passing cases, six process checks, one failed synchronous string-result stress deadline, 28 case skips and two complete-file skips. Its complete fs.test.ts produced 261 passes and one ten-second deadline failure. That failure is retained. A fresh complete-file recheck passes 262 cases with seven original skips. The later 140-file unchanged filesystem/FileHandle batch and every independent validator pass: 393 cases, 126 process checks, zero failures, 36 original case skips and three complete-file skips. Original iterations, assertions and ten-second deadlines are unchanged. These are separate phases; overlapping cases are not counted as additional unique coverage.

The post-change 200-traversal diagnostic counts the same 5,597 entries: Home takes 2.70/3.26 seconds for strings/Dirents, installed Bun 1.4.2 2.02/2.57 seconds, installed Node v26.10.0 1.60/2.16 seconds. A diagnostic retaining 200 fresh arrays and separating sorting/equality takes Home 5.31/3.60 seconds. With the pinned runner’s GC, integrity, quiet-log and transpiler-cache flags, Home takes 2.39/2.46 seconds and installed Bun 19.72/14.68 seconds. Host conditions and runtime versions vary, so the full timing differences are not attributed solely to the algorithm. Installed Bun is not a rebuilt pinned-source reference. Diagnostics are not original test pass credit.

The passing selection retains platform skips and the missing pinned common.hasTemporal gate; those remain acceptance gaps. [#896](https://github.com/home-lang/home/issues/896) retains robust performance, post-timeout descriptor accounting and pinned-reference acceptance. [#897](https://github.com/home-lang/home/issues/897) records the next observed native directory-data gaps: undefined buffer Dirent names and ignored recursive asynchronous name encodings. Node, installed Bun and Home probe data are retained; Home and installed Bun share those gaps. No production fix is claimed for #897.

[#66](https://github.com/home-lang/home/issues/66) remains the complete feature/suite/all-platform goal. Passing this bounded selection does not establish full-suite or independent-build acceptance. Deterministic gzip retains successful runs, the earlier failure, all commands/flags and independent validators; the manifest hashes uncompressed bytes and committed blobs are independently audited before publication.
