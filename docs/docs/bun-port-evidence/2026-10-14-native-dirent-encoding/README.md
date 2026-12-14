---
description: "Verification evidence archive (2026-10-14-native-dirent-encoding): Native Dirent buffers and recursive name encodings."
---

# Native Dirent buffers and recursive name encodings

Source `5e3cdf8c8` completes the local #897 batch in owned native Zig code. withFileTypes dispatch precedes plain byte-array selection. Dirent names retain raw bytes and become Node Buffers; plain readdir byte arrays also become Node Buffers rather than Uint8Arrays. Root Buffer paths preserve caller identity, sibling descendant parent Buffers share identity, and root strings preserve spelling. Parent displays encode the whole relative directory while traversal keeps filesystem bytes. Recursive async names apply the requested encoding. UTF-16 parent construction preserves lone surrogates. Bun’s legacy path alias is retained.

Native ownership transfers allocations to Buffer deallocators. Parent caches are created on the JS thread, results are rooted during allocation, remaining entries are freed after conversion errors, and recursive workers copy argument StringImpl code units privately. The general parent builder uses bulk code-unit copies; ASCII UTF-8 parents use a bounded native fast path. SDK class/global-object layouts and C wrapper signatures are unchanged.

Final native build: 56/56. Node/Home encoding and concurrent traversal controls and the existing traversal control pass under GC/integrity stress flags. The control covers sync/callback/promise calls, recursive/nonrecursive options, all nine encoding names, string/Buffer roots and trailing separators, kinds, root/sibling parent identities, multilevel display parents, retained-buffer GC ownership, lone-surrogate strings and concurrent traversal across 128 directories. APFS rejects invalid UTF-8 filenames with EILSEQ; that limitation is recorded, and raw-byte Linux plus Windows acceptance remain open.

The final 140-file unchanged filesystem/FileHandle batch and every validator pass: 393 cases, 126 process checks, zero failures, 36 original case skips and three complete-file skips. The complete fs.test.ts passes all 262 cases with seven skips under its original 200 stress iterations and ten-second deadlines. Source and executable identities are retained. Overlapping phases are not additional unique coverage.

Development failures are preserved: an obsolete-argument compiler error; a plain Uint8Array control failure; a control oracle that used Home’s independently broken lone-surrogate path.join; an initial complete-file unreachable-code abort with no completed cases; a symbols-enabled build stopped at the 8 GB ceiling; and later retained deadline failures. Private worker copies removed the abort in subsequent observed runs, and bulk/ASCII parent construction retained the requested semantics while restoring the original deadline in the final batch. This is evidence for the correction, not proof that host-sensitive stress acceptance is complete. The separate pure-path code-unit gap is #898. The ABI verification passes all ten tests with 58 assertions; final Pickier and diff checks pass.

[#897](https://github.com/home-lang/home/issues/897) retains cross-platform, raw-byte and lifecycle acceptance. [#896](https://github.com/home-lang/home/issues/896) retains robust stress and pinned-reference acceptance. [#898](https://github.com/home-lang/home/issues/898) tracks pure path strings. [#66](https://github.com/home-lang/home/issues/66) remains the entire feature/suite/all-platform objective, not fulfilled by this bounded native checkpoint.

Raw artifacts use deterministic gzip and uncompressed-byte hashes. Committed Git blobs are audited independently before publication. Cache cleanup details are summarized without publishing unrelated browser-cache filenames.
