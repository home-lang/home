---
description: "Verification evidence archive (2026-10-15-native-path-format-coercion): Native path format coercion."
---

# Native path format coercion

Source `6826c3f99d8575d1548654cafa00cb8385429c6d` ports #900 in owned native Zig. Path format now reads the original extension's index zero before coercion, compares that value strictly with the dot string, and preserves the original field's truthiness when deciding whether to prepend a dot. The native adapter retains short-circuit getter order, root identity, direct base returns, empty coercions, symbols and thrown getter/coercion values. Returned indexed values and retained fields remain rooted across user callbacks and collection. UTF-16 code units survive native output construction.

Home's general getTruthy helper deliberately preserves false and zero for Bun option objects. Path format now uses a local property read followed by the engine's JavaScript ToBoolean, matching the path API without changing those other option contracts. Raw object truthiness remains separate from coerced string length, so an object returning an empty string still participates as a directory, base or extension.

Final native build: 56/56 steps. The final control passes all 358 comparisons against actual Node v26.10.0. It covers primitive fields (including zero BigInt, negative zero, NaN and Infinity), boxed objects, indexed getters, coercion order, root mutation, direct return identity, symbols, arbitrary thrown values, collection, lone surrogates and long paths. All earlier 2,601 code-unit and 464 Unicode comparisons pass under this executable, for 3,423 actual Node comparisons. Installed Bun 1.4.2 remains a separate failing baseline, not a rebuilt pinned reference.

The fresh unchanged 157-file path/filesystem/FileHandle batch passes all independent validators: 396 passing cases, 142 successful process checks, zero failures, 37 case skips and three skipped files. The Dirent encoding/concurrency control passes with its APFS invalid-filename limitation retained. The full corpus audit verifies 12,996 entries and the explicit adopted upstream TLS fixture revision. Native ABI checks pass 10 tests/58 assertions; Pickier and Zig formatting pass. SDK class/global layouts and ABI headers remain unchanged.

The baseline probe records two extension-object mismatches for both path variants. The first 310-row implementation control exposed use of Bun option truthiness; its failure remains retained. The final control uses actual JavaScript falsy semantics. The source-confirmation build incorporates indexed-return rooting. Original corpus bytes, assertions, deadlines and admission rules remain unchanged; no failed run or skip receives passing credit.

[#900](https://github.com/home-lang/home/issues/900) retains actual Windows and rebuilt pinned-reference acceptance. [#898](https://github.com/home-lang/home/issues/898) and [#899](https://github.com/home-lang/home/issues/899) retain their platform gates. [#66](https://github.com/home-lang/home/issues/66) remains the entire feature/suite/all-platform objective. The next broad audit is Bake/HMR: an owned source excerpt records the existing relaxed ClientFile.Packed invariant as unfinished work, with no Bake implementation or passing claim in this checkpoint.

The manifest identifies source/executable hashes and deterministic gzip artifacts with uncompressed-byte hashes. Committed Git blobs are independently verified before publication.
