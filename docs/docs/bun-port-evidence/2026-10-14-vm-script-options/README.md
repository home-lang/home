---
description: "Verification evidence archive (2026-10-14-vm-script-options): Native script option parsing and empty cached data."
---

# Native script option parsing and empty cached data

This checkpoint contributes to #66 and #891. The broader VM lifetime acceptance in #885 remains open.

Construction and execution now parse independent option sets. Construction snapshots filename, lineOffset, columnOffset, cachedData, produceCachedData and importModuleDynamically before validation, using ordinary property reads and a scoped GC-traced buffer. It ignores context metadata, timeout and microtaskMode. Execution ignores construction fields and reads/validates timeout before snapshotting displayErrors and breakOnSigint. Arrays/functions and their Proxy wrappers are rejected as option objects. Virtual Proxy values work without has-property operations, and later getter exceptions preserve their identity.

Execution timeouts use the positive uint32 range. Signed int32 source offsets are validated numerically, so negative zero and integer values loaded from double-backed JS arrays are accepted. Raw ArrayBuffer cachedData is rejected; Buffer, typed-array and DataView inputs retain their existing cache path. Empty supplied caches are distinguished from omitted cachedData and rejected because they cannot contain a bytecode header. The marker is a constructor-local parsing output; the accepted native class header/layout and ABI checks remain unchanged. Fresh cache data can still be produced after empty input is rejected.

Source `197c167da` passed the 56-step native build, 59 unchanged files from Bun commit `4982b91e3702094330f3be3883354c52b8c01323`, and seven focused commands. The original reports contain 14 passing registered test cases and 54 passing process checks, with no failed files, skips, TODOs, filtering, retries or crashes. Node/Home memory and option regressions, Home context collection and inspector console checks, and the three diagnostic commands completed. Pickier and whitespace checks passed. All 59 original Git-object and native executable launch identities were verified.

The complete diagnostic comparisons remain in the manifest. Twelve of fourteen script rows match Node; the two full Proxy traces differ on Node's internal parsing-context and debugger-first-line symbols. Fifteen of seventeen bounds rows match; two warm-source cache rows retain different rejection flags. Fresh-source empty-cache JSON agrees exactly across all three Buffer/view inputs. These unresolved rows receive no full-match credit, and #891 remains open.

The original cached-data GC fixture reused an already-compiled source. V8's in-memory compilation cache made its rejection flag unsuitable for checking the supplied invalid cache. The fixture now uses fresh source while keeping the rejection assertion. The failed fixture, the first unavailable-cast compiler error, the rejected class-layout experiment and prior complete native reports are retained. No ABI guard, resource threshold or test deadline was disabled.

The manifest records source and executable hashes, every original identity and 798 deterministic gzip artifact identities. Tests used the 3,840 MB guard and compilation used 8,192 MB. This evidence does not establish the full Bun suite, other platforms, independent runtime builds or the remaining inspector/parsing-context integration.
