---
title: Compatibility & 100% Coverage Roadmap
description: Live per-category pass counts across the complete upstream TypeScript, Node.js, Bun, and Web Platform test suites.
---

# Compatibility & 100% Coverage Roadmap

_Generated on 2026-12-07 19:58 UTC against commit `27d2e51d0` (`zig-js@0.2.4`) directly from the real upstream **TypeScript**, **Node.js**, **Bun**, and **Web Platform** test suites vendored in this repository._

> **100% honest accounting:** Every upstream test suite required for true 100% compatibility is included in the denominator — including suites we have not wired yet (such as TypeScript `fourslash/`, Bun `napi/`, or Node.js `http2`/`tls`/`dgram`/`cluster`). Platform or environment skips (`1..0 # Skipped:`, Windows/Linux-only guards, or Bun `*.test.*` files with `0 pass`) are reported strictly under **Skipped** and are **never** counted as passing.

## 100% Compatibility Roadmap Overview

| Ecosystem | Genuine Passed | Skipped / Env | Remaining to 100% | Full 100% Denominator | Runnable Pass Rate | Overall 100% Progress |
|---|---:|---:|---:|---:|---:|---|
| **TypeScript** (`tsc` / `tsgo` + LSP) | 5,522 | 354 | 12,028 | 17,550 | **53.1%** (wired) | `███░░░░░░░` **31.5%** |
| **Node.js** (`nodejs/node` + Bun `js/node`) | 705 | 725 | 2,428 | 3,133 | **29.3%** | `██░░░░░░░░` **22.5%** |
| **Bun** (all 17 Bun suites) | 146 | 69 | 1,238 | 1,384 | **11.1%** | `█░░░░░░░░░` **10.5%** |
| **Web Platform** (`js/web`) | 12 | 7 | 139 | 151 | **8.3%** | `█░░░░░░░░░` **7.9%** |

## 1. TypeScript Compatibility Roadmap

### TypeScript Corpora & Compiler Gates (Full 100% Denominator)

| Suite / Corpus | Source | Passed | Skipped | Failed / Unwired | Total | Pass Rate | Status |
|---|---|---:|---:|---:|---:|---:|---|
| **TypeScript CLI & Checker Parity (vs TS 7.0.2 & 5.9.3)** | `scripts/tests/test-ts-*.py` | 30 | 0 | 0 | 30 | **100.0%** | 🟢 Complete |
| **Official TypeScript Conformance Corpus (coarse)** | `_submodules/typescript-go/_submodules/TypeScript/tests/cases/conformance/**` | 3,778 | 354 | 64 | 4,196 | **98.3%** | 🟢 High |
| **Official TypeScript Compiler Corpus (coarse)** | `_submodules/typescript-go/_submodules/TypeScript/tests/cases/compiler/**` | 1,714 | 0 | 4,823 | 6,537 | **98.1%** | 🟡 Partial |
| **Official TypeScript Fourslash (LSP / Language Service)** | `_submodules/.../cases/fourslash/**` | 0 | 0 | 6,567 | 6,567 | **0.0%** | 🔴 Harness not yet wired |
| **Official TypeScript Projects (`--build` / composite)** | `_submodules/.../cases/projects/**` | 0 | 0 | 198 | 198 | **0.0%** | 🔴 Harness not yet wired |
| **Official TypeScript Transpile (`transpileModule`)** | `_submodules/.../cases/transpile/**` | 0 | 0 | 22 | 22 | **0.0%** | 🔴 Harness not yet wired |
| **Diagnostic Codes Emitted** | `docs/docs/TS_DIAGNOSTIC_CODE_STATUS.md` | 1,620 | 459 (dead/ref) | 0 | 2,079 | **100.0%** (reachable) | 🟢 Complete |
| **LSP Wire Methods (LSP 3.17 / 3.18)** | `packages/ts_lsp_server/` | 76 | 0 | 4 | 80 | **95.0%** | 🟢 High |
| **Zod 4.5.2 Unmodeled-Any Provenance Ratchet** | `scripts/ts-unmodeled-any-ratchet.py` | 106 files | 0 | 0 regressions | 106 files | **100.0%** (`3 <= 3`) | 🟢 Passing |

### Official TypeScript Conformance by Category (33 Categories)

| Category | Passed | Failed | Total | Pass Rate | Progress |
|---|---:|---:|---:|---:|---|
| `(other)` | 1164 | 21 | 1185 | **98.2%** | `██████████` |
| `es6` | 669 | 5 | 674 | **99.3%** | `██████████` |
| `parser` | 626 | 2 | 628 | **99.7%** | `██████████` |
| `types` | 599 | 14 | 613 | **97.7%** | `██████████` |
| `expressions` | 335 | 5 | 340 | **98.5%** | `██████████` |
| `classes` | 287 | 3 | 290 | **99.0%** | `██████████` |
| `async` | 118 | 0 | 118 | **100.0%** | `██████████` |
| `internalModules` | 57 | 2 | 59 | **96.6%** | `██████████` |
| `interfaces` | 56 | 0 | 56 | **100.0%** | `██████████` |
| `override` | 24 | 0 | 24 | **100.0%** | `██████████` |
| `es7` | 23 | 0 | 23 | **100.0%** | `██████████` |
| `salsa` | 18 | 2 | 20 | **90.0%** | `█████████░` |
| `statements` | 17 | 0 | 17 | **100.0%** | `██████████` |
| `jsdoc` | 13 | 2 | 15 | **86.7%** | `█████████░` |
| `enums` | 12 | 1 | 13 | **92.3%** | `█████████░` |
| `functions` | 13 | 0 | 13 | **100.0%** | `██████████` |
| `generators` | 13 | 0 | 13 | **100.0%** | `██████████` |
| `references` | 12 | 1 | 13 | **92.3%** | `█████████░` |
| `constEnums` | 9 | 0 | 9 | **100.0%** | `██████████` |
| `emitter` | 9 | 0 | 9 | **100.0%** | `██████████` |
| `jsx` | 8 | 1 | 9 | **88.9%** | `█████████░` |
| `ambient` | 8 | 0 | 8 | **100.0%** | `██████████` |
| `externalModules` | 6 | 2 | 8 | **75.0%** | `████████░░` |
| `importDefer` | 4 | 1 | 5 | **80.0%** | `████████░░` |
| `decorators` | 4 | 0 | 4 | **100.0%** | `██████████` |
| `es2024` | 3 | 0 | 3 | **100.0%** | `██████████` |
| `asyncGenerators` | 2 | 0 | 2 | **100.0%** | `██████████` |
| `additionalChecks` | 1 | 0 | 1 | **100.0%** | `██████████` |
| `declarationEmit` | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `directives` | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `es2023` | 1 | 0 | 1 | **100.0%** | `██████████` |
| `esDecorators` | 1 | 0 | 1 | **100.0%** | `██████████` |
| `esnext` | 1 | 0 | 1 | **100.0%** | `██████████` |

## 2. Node.js Compatibility Roadmap (All 47 Core Modules)

### Official Node.js & Bun-Node Test Suites

| Suite | Source | Genuine Passed | Skipped | Failed | Total | Runnable Pass Rate | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 659 | 691 | 1,468 | 2,818 | **31.0%** | `██░░░░░░░░` 23.4% |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 12 | 17 | 21 | 50 | **36.4%** | `██░░░░░░░░` 24.0% |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 34 | 17 | 214 | 265 | **13.7%** | `█░░░░░░░░░` 12.8% |

### Complete 47-Module Node.js Core Roadmap

| Module | Status | Official `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Roadmap to 100% |
|---|---|---:|---:|---|
| `node:assert` | 🟡 Partial | 3 / 0 / 15 | 1 / 5 | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟡 Partial | 9 / 0 / 18 | 1 / 5 | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟡 Partial | 11 / 7 / 64 | — | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | 17 / 3 / 89 | 0 / 8 | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟡 Partial | 10 / 3 / 54 | — | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟡 Partial | 4 / 0 / 14 | 1 / 2 | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | 19 / 88 / 107 | 2 / 17 | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟡 Partial | 41 / 4 / 66 | 0 / 1 | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟡 Partial | 8 / 18 / 35 | 0 / 1 | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟡 Partial | 3 / 0 / 23 | 1 / 3 | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟡 Partial | 1 / 1 / 4 | — | Legacy domain error-catching context |
| `node:events` | 🟡 Partial | 22 / 0 / 39 | 0 / 1 | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟡 Partial | 65 / 8 / 328 | 2 / 21 | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟡 Partial | 65 / 8 / 328 | 2 / 21 | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟡 Partial | 122 / 9 / 357 | 5 / 22 | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🔴 Planned | 0 / 269 / 272 | 0 / 5 | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🔴 Planned | 0 / 62 / 62 | — | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟡 Partial | 1 / 1 / 3 | 0 / 2 | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | 14 / 2 / 45 | 1 / 8 | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟡 Partial | 64 / 3 / 143 | 1 / 7 | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟡 Partial | 2 / 0 / 5 | 0 / 1 | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟡 Partial | 7 / 0 / 16 | 8 / 19 | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🔴 Planned | 0 / 0 / 1 | 0 / 1 | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | 28 / 1 / 84 | 2 / 17 | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🔴 Planned | 0 / 0 / 1 | — | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟡 Partial | 2 / 0 / 4 | — | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🔴 Planned | 0 / 5 / 19 | 0 / 7 | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | 1 / 0 / 5 | — | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟡 Partial | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟡 Partial | 54 / 2 / 260 | 0 / 2 | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟡 Partial | 54 / 2 / 260 | 0 / 2 | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟡 Partial | 54 / 2 / 260 | 0 / 2 | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟡 Partial | 54 / 2 / 260 | 0 / 2 | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🔴 Planned | 0 / 0 / 3 | 0 / 1 | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | 4 / 0 / 7 | 0 / 1 | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟡 Partial | 31 / 2 / 56 | 0 / 1 | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟡 Partial | 31 / 2 / 56 | 0 / 1 | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🔴 Planned | 2 / 149 / 151 | 0 / 22 | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | — | — | V8/runtime trace category recording |
| `node:tty` | 🔴 Planned | 0 / 0 / 3 | — | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟡 Partial | 8 / 0 / 38 | 4 / 17 | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | 4 / 4 / 22 | 1 / 17 | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | 3 / 0 / 5 | 0 / 2 | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | 21 / 0 / 97 | 0 / 7 | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟡 Partial | 13 / 2 / 55 | 1 / 5 | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | 13 / 1 / 57 | 0 / 9 | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

### Official Node.js `test/parallel` by Subsystem (659/2127 runnable passed, 691 skipped)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate | Progress |
|---|---:|---:|---:|---:|---:|---|
| `http` | 122 | 9 | 226 | 357 | **35.1%** | `████░░░░░░` |
| `fs` | 65 | 8 | 255 | 328 | **20.3%** | `██░░░░░░░░` |
| `http2` | 0 | 269 | 3 | 272 | **0.0%** | `░░░░░░░░░░` |
| `stream` | 54 | 2 | 204 | 260 | **20.9%** | `██░░░░░░░░` |
| `tls` | 2 | 149 | 0 | 151 | **100.0%** | `██████████` |
| `net` | 64 | 3 | 76 | 143 | **45.7%** | `█████░░░░░` |
| `crypto` | 19 | 88 | 0 | 107 | **100.0%** | `██████████` |
| `vm` | 21 | 0 | 76 | 97 | **21.6%** | `██░░░░░░░░` |
| `child_process` | 17 | 3 | 69 | 89 | **19.8%** | `██░░░░░░░░` |
| `process` | 28 | 1 | 55 | 84 | **33.7%** | `███░░░░░░░` |
| `dgram` | 41 | 4 | 21 | 66 | **66.1%** | `███████░░░` |
| `buffer` | 11 | 7 | 46 | 64 | **19.3%** | `██░░░░░░░░` |
| `https` | 0 | 62 | 0 | 62 | **0.0%** | `░░░░░░░░░░` |
| `zlib` | 13 | 1 | 43 | 57 | **23.2%** | `██░░░░░░░░` |
| `timers` | 31 | 2 | 23 | 56 | **57.4%** | `██████░░░░` |
| `worker_threads` | 13 | 2 | 40 | 55 | **24.5%** | `██░░░░░░░░` |
| `cluster` | 10 | 3 | 41 | 54 | **19.6%** | `██░░░░░░░░` |
| `module` | 14 | 2 | 29 | 45 | **32.6%** | `███░░░░░░░` |
| `events` | 22 | 0 | 17 | 39 | **56.4%** | `██████░░░░` |
| `url` | 8 | 0 | 30 | 38 | **21.1%** | `██░░░░░░░░` |
| `diagnostics_channel` | 8 | 18 | 9 | 35 | **47.1%** | `█████░░░░░` |
| `eslint` | 0 | 24 | 0 | 24 | **0.0%** | `░░░░░░░░░░` |
| `dns` | 3 | 0 | 20 | 23 | **13.0%** | `█░░░░░░░░░` |
| `util` | 4 | 4 | 14 | 22 | **22.2%** | `██░░░░░░░░` |
| `readline` | 0 | 5 | 14 | 19 | **0.0%** | `░░░░░░░░░░` |
| `async_hooks` | 9 | 0 | 9 | 18 | **50.0%** | `█████░░░░░` |
| `path` | 7 | 0 | 9 | 16 | **43.8%** | `████░░░░░░` |
| `assert` | 3 | 0 | 12 | 15 | **20.0%** | `██░░░░░░░░` |
| `console` | 4 | 0 | 10 | 14 | **28.6%** | `███░░░░░░░` |
| `promise` | 4 | 0 | 6 | 10 | **40.0%** | `████░░░░░░` |
| `whatwg` | 4 | 0 | 6 | 10 | **40.0%** | `████░░░░░░` |
| `encoding` | 2 | 0 | 6 | 8 | **25.0%** | `██░░░░░░░░` |
| `debugger` | 0 | 7 | 0 | 7 | **0.0%** | `░░░░░░░░░░` |
| `file` | 1 | 0 | 6 | 7 | **14.3%** | `█░░░░░░░░░` |
| `pipe` | 3 | 1 | 3 | 7 | **50.0%** | `█████░░░░░` |
| `test_runner` | 4 | 0 | 3 | 7 | **57.1%** | `██████░░░░` |
| `os` | 2 | 0 | 3 | 5 | **40.0%** | `████░░░░░░` |
| `repl` | 1 | 0 | 4 | 5 | **20.0%** | `██░░░░░░░░` |
| `shadow` | 1 | 0 | 4 | 5 | **20.0%** | `██░░░░░░░░` |
| `v8` | 3 | 0 | 2 | 5 | **60.0%** | `██████░░░░` |
| `common` | 1 | 0 | 3 | 4 | **25.0%** | `██░░░░░░░░` |
| `domain` | 1 | 1 | 2 | 4 | **33.3%** | `███░░░░░░░` |
| `global` | 1 | 1 | 2 | 4 | **33.3%** | `███░░░░░░░` |
| `promises` | 0 | 0 | 4 | 4 | **0.0%** | `░░░░░░░░░░` |
| `querystring` | 2 | 0 | 2 | 4 | **50.0%** | `█████░░░░░` |
| `quic` | 0 | 4 | 0 | 4 | **0.0%** | `░░░░░░░░░░` |
| `signal` | 2 | 0 | 2 | 4 | **50.0%** | `█████░░░░░` |
| `stdio` | 2 | 0 | 2 | 4 | **50.0%** | `█████░░░░░` |
| `icu` | 0 | 1 | 2 | 3 | **0.0%** | `░░░░░░░░░░` |
| `inspector` | 1 | 1 | 1 | 3 | **50.0%** | `█████░░░░░` |
| `microtask` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `socket` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `string_decoder` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `tty` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `blocklist` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `cli` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `errors` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `eval` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `exception` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `intl` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `memory` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `no` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `abortsignal` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `arm` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `atomics` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `bad` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `beforeexit` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `client` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `eventsource` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `finalization` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `handle` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `instanceof` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `kill` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `math` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `messagechannel` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `permission` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `ref` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `regression` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `resource` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `sync` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `utf8` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |

## 3. Bun Compatibility Roadmap (All 19 Upstream Bun Suites)

| Suite | Source | Genuine Passed | Skipped / 0-pass | Failed | Total | Runnable Pass Rate | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Bun Core Runtime (js/bun)** | `packages/runtime/test/test/js/bun/**` | 63 | 19 | 346 | 428 | **15.4%** | `█░░░░░░░░░` 14.7% |
| **Bun Regressions (regression/)** | `packages/runtime/test/test/regression/**` | 62 | 18 | 316 | 396 | **16.4%** | `██░░░░░░░░` 15.7% |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 34 | 17 | 214 | 265 | **13.7%** | `█░░░░░░░░░` 12.8% |
| **Bun CLI (cli/)** | `packages/runtime/test/test/cli/**` | 7 | 3 | 142 | 152 | **4.7%** | `░░░░░░░░░░` 4.6% |
| **Web Platform APIs (js/web)** | `packages/runtime/test/test/js/web/**` | 12 | 7 | 132 | 151 | **8.3%** | `█░░░░░░░░░` 7.9% |
| **Bun Third-Party Ecosystem (js/third_party/)** | `packages/runtime/test/test/js/third_party/**` | 0 | 2 | 118 | 120 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun Bundler (bundler/)** | `packages/runtime/test/test/bundler/**` | 4 | 0 | 88 | 92 | **4.3%** | `░░░░░░░░░░` 4.3% |
| **Bun N-API (napi/)** | `packages/runtime/test/test/napi/**` | 0 | 0 | 60 | 60 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun SQL (js/sql/)** | `packages/runtime/test/test/js/sql/**` | 4 | 13 | 18 | 35 | **18.2%** | `█░░░░░░░░░` 11.4% |
| **Bun Bake / DevServer (bake/)** | `packages/runtime/test/test/bake/**` | 1 | 0 | 23 | 24 | **4.2%** | `░░░░░░░░░░` 4.2% |
| **Bun Integration (integration/)** | `packages/runtime/test/test/integration/**` | 2 | 1 | 18 | 21 | **10.0%** | `█░░░░░░░░░` 9.5% |
| **Bun Deno Compat (js/deno/)** | `packages/runtime/test/test/js/deno/**` | 3 | 1 | 12 | 16 | **20.0%** | `██░░░░░░░░` 18.8% |
| **Bun Valkey / Redis (js/valkey/)** | `packages/runtime/test/test/js/valkey/**` | 0 | 11 | 4 | 15 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun Internals (internal/)** | `packages/runtime/test/test/internal/**` | 0 | 1 | 13 | 14 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun First-Party (js/first_party/)** | `packages/runtime/test/test/js/first_party/**` | 0 | 0 | 5 | 5 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun Workerd Compat (js/workerd/)** | `packages/runtime/test/test/js/workerd/**` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun JUnit Reporter (js/junit-reporter/)** | `packages/runtime/test/test/js/junit-reporter/**` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun V8 C++ API (v8/)** | `packages/runtime/test/test/v8/**` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` 0.0% |
| **Bun Config (config/)** | `packages/runtime/test/test/config/**` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` 0.0% |

### Bun Core Runtime (`js/bun`) by Category (48 Categories)

| Category | Genuine Passed | Skipped / 0-pass | Failed | Total | Runnable Pass Rate | Progress |
|---|---:|---:|---:|---:|---:|---|
| `test` | 17 | 3 | 55 | 75 | **23.6%** | `██░░░░░░░░` |
| `util` | 11 | 2 | 43 | 56 | **20.4%** | `██░░░░░░░░` |
| `http` | 4 | 2 | 42 | 48 | **8.7%** | `█░░░░░░░░░` |
| `spawn` | 6 | 2 | 32 | 40 | **15.8%** | `██░░░░░░░░` |
| `shell` | 5 | 0 | 33 | 38 | **13.2%** | `█░░░░░░░░░` |
| `resolve` | 5 | 2 | 29 | 36 | **14.7%** | `█░░░░░░░░░` |
| `css` | 1 | 0 | 15 | 16 | **6.2%** | `█░░░░░░░░░` |
| `s3` | 0 | 1 | 10 | 11 | **0.0%** | `░░░░░░░░░░` |
| `(root)` | 1 | 3 | 5 | 9 | **16.7%** | `██░░░░░░░░` |
| `glob` | 2 | 0 | 4 | 6 | **33.3%** | `███░░░░░░░` |
| `jsc` | 3 | 0 | 3 | 6 | **50.0%** | `█████░░░░░` |
| `md` | 3 | 0 | 3 | 6 | **50.0%** | `█████░░░░░` |
| `cookie` | 1 | 0 | 4 | 5 | **20.0%** | `██░░░░░░░░` |
| `ffi` | 0 | 1 | 4 | 5 | **0.0%** | `░░░░░░░░░░` |
| `net` | 0 | 1 | 4 | 5 | **0.0%** | `░░░░░░░░░░` |
| `transpiler` | 0 | 0 | 5 | 5 | **0.0%** | `░░░░░░░░░░` |
| `image` | 0 | 0 | 4 | 4 | **0.0%** | `░░░░░░░░░░` |
| `websocket` | 1 | 0 | 3 | 4 | **25.0%** | `██░░░░░░░░` |
| `console` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `cron` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `crypto` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `io` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `sqlite` | 1 | 0 | 2 | 3 | **33.3%** | `███░░░░░░░` |
| `terminal` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `udp` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `webview` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `yaml` | 1 | 0 | 2 | 3 | **33.3%** | `███░░░░░░░` |
| `dns` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `jsc-stress` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `json5` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `plugin` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `sourcemap` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `binary` | 0 | 1 | 0 | 1 | **0.0%** | `░░░░░░░░░░` |
| `bundler` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `compile` | 0 | 1 | 0 | 1 | **0.0%** | `░░░░░░░░░░` |
| `fetch` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `import-attributes` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `ini` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `jsonc` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `jsonl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `patch` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `perf` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `perf_hooks` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `repl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `stream` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `sys` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `typescript` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `wasm` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |

## 4. Web Platform APIs (`js/web`) Roadmap (17 Categories)

| Category | Genuine Passed | Skipped / 0-pass | Failed | Total | Runnable Pass Rate | Progress |
|---|---:|---:|---:|---:|---:|---|
| `fetch` | 5 | 3 | 53 | 61 | **8.6%** | `█░░░░░░░░░` |
| `websocket` | 1 | 3 | 19 | 23 | **5.0%** | `░░░░░░░░░░` |
| `workers` | 0 | 0 | 12 | 12 | **0.0%** | `░░░░░░░░░░` |
| `encoding` | 0 | 0 | 8 | 8 | **0.0%** | `░░░░░░░░░░` |
| `timers` | 2 | 0 | 6 | 8 | **25.0%** | `██░░░░░░░░` |
| `streams` | 0 | 0 | 7 | 7 | **0.0%** | `░░░░░░░░░░` |
| `(root)` | 1 | 0 | 5 | 6 | **16.7%** | `██░░░░░░░░` |
| `html` | 0 | 0 | 5 | 5 | **0.0%** | `░░░░░░░░░░` |
| `console` | 1 | 0 | 3 | 4 | **25.0%** | `██░░░░░░░░` |
| `request` | 0 | 0 | 4 | 4 | **0.0%** | `░░░░░░░░░░` |
| `abort` | 2 | 0 | 1 | 3 | **66.7%** | `███████░░░` |
| `broadcastchannel` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `crypto` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `url` | 0 | 1 | 1 | 2 | **0.0%** | `░░░░░░░░░░` |
| `intl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `urlpattern` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `util` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |

## 5. Top Failure Blockers (Priority Engineering Queue)

### Official Node.js (test/parallel)

| Count | Top Error |
|---:|---|
| 210 | `TIMEOUT (4.0s)` |
| 139 | `PASS <path> (0 pass, 0 skip, 0 todo)` |
| 130 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 115 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 97 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Missing expected exception` |
| 49 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 25 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 21 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |

### Bun Core Runtime (js/bun)

| Count | Top Error |
|---:|---|
| 58 | `TIMEOUT (4.0s)` |
| 9 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 7 | `Error: Expected function to throw` |
| 7 | `Error: Expected 1 to be 0` |
| 6 | `home-tool (zig-js): TypeError: Cannot destructure property 'minifyTest' from null or undefined value` |
| 6 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 6 | `home-tool (zig-js): Error: cannot emit module <path>` |
| 6 | `Error: Inline snapshot mismatch:` |

### Web Platform APIs (js/web)

| Count | Top Error |
|---:|---|
| 47 | `TIMEOUT (4.0s)` |
| 7 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 3 | `Error: Expected function to throw` |
| 3 | `RangeError: The encoding label provided is invalid.` |
| 3 | `SyntaxError: JSON Parse error: Unexpected EOF` |
| 2 | `home-tool (zig-js): Error: cannot resolve module node:tls from <path>` |
| 2 | `home-tool (zig-js): Error: cannot resolve module ws from <path>` |
| 1 | `Error: Expected { name: "AbortError", message: "This operation was aborted", code: 20, INDEX_SIZE_ERR: 1, DOMSTRING_SIZE` |

### Bun Node.js Compat (js/node)

| Count | Top Error |
|---:|---|
| 17 | `TIMEOUT (4.0s)` |
| 12 | `at NodeAssertionError (home:tool-node-compat-ext-install:<line>)` |
| 9 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 9 | `home-tool (zig-js): Error: cannot resolve module tls from <path>` |
| 9 | `home-tool (zig-js): Error: cannot resolve module node:tls from <path>` |
| 4 | `home-tool (zig-js): Error: cannot resolve module node:http2 from <path>` |
| 3 | `Error: Expected 2 to be 0` |
| 2 | `Error: Expected thrown error (The "string" argument must be of type string) to match "The \"string\" argument must be of` |

### Official TypeScript Conformance Suite (coarse)

| Count | Top Error |
|---:|---|
| 38 | `@@ diagnostic mismatch` |
| 19 | `TIMEOUT (45.0s)` |
| 7 | `expected at least one diagnostic; got none` |

## Reproducing Locally

```bash
# Run the full per-commit regression gate (534+ Bun/Node + 30 TS CLI suites)
bash scripts/run-all-compat-tests.sh --full

# Re-measure ALL upstream TypeScript, Node.js, Bun, and Web suites and regenerate this page
python3 scripts/run-upstream-compat-suite.py --suites all --workers 8
```
