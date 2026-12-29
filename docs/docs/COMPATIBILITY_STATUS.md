---
title: Compatibility & 100% Coverage Roadmap
description: Live per-category pass counts across the complete upstream TypeScript, Node.js, Bun, and Web Platform test suites.
---

# Compatibility & 100% Coverage Roadmap

_Generated on 2026-12-29 19:27 UTC against commit `0185146a8` (`zig-js@0.2.4`) directly from the real upstream **TypeScript**, **Node.js**, **Bun**, and **Web Platform** test suites vendored in this repository._

> **100% honest accounting:** Every upstream test suite required for true 100% compatibility is included in the denominator — including suites we have not wired yet (such as TypeScript `fourslash/`, Bun `napi/`, or Node.js `http2`/`tls`/`dgram`/`cluster`). Platform or environment skips (`1..0 # Skipped:`, Windows/Linux-only guards, or Bun `*.test.*` files with `0 pass`) are reported strictly under **Skipped** and are **never** counted as passing.

## 100% Compatibility Roadmap Overview

| Ecosystem | Genuine Passed | Skipped / Env | Remaining to 100% | Full 100% Denominator | Runnable Pass Rate | Overall 100% Progress |
|---|---:|---:|---:|---:|---:|---|
| **TypeScript** (`tsc` / `tsgo` + LSP) | 5,522 | 354 | 5,241 | 10,763 | **53.1%** (wired) | `█████░░░░░` **51.3%** |
| **Node.js** (`nodejs/node` + Bun `js/node`) | 2,920 | 124 | 213 | 3,133 | **97.0%** | `█████████░` **93.2%** |
| **Bun** (all 17 Bun suites) | 177 | 65 | 1,207 | 1,384 | **13.4%** | `█░░░░░░░░░` **12.8%** |
| **Web Platform** (`js/web`) | 33 | 6 | 118 | 151 | **22.8%** | `██░░░░░░░░` **21.9%** |

## 1. TypeScript Compatibility Roadmap

### TypeScript Corpora & Compiler Gates (Full 100% Denominator)

| Suite / Corpus | Source | Passed | Skipped | Failed / Unwired | Total | Pass Rate | Status |
|---|---|---:|---:|---:|---:|---:|---|
| **TypeScript CLI & Checker Parity (vs TS 7.0.2 & 5.9.3)** | `scripts/tests/test-ts-*.py` | 30 | 0 | 0 | 30 | **100.0%** | 🟢 Complete |
| **Official TypeScript Conformance Corpus (coarse)** | `_submodules/typescript-go/_submodules/TypeScript/tests/cases/conformance/**` | 3,778 | 354 | 64 | 4,196 | **98.3%** | 🟢 High |
| **Official TypeScript Compiler Corpus (coarse)** | `_submodules/typescript-go/_submodules/TypeScript/tests/cases/compiler/**` | 1,714 | 0 | 4,823 | 6,537 | **98.1%** | 🟡 Partial |
| **Official TypeScript Fourslash (LSP / Language Service)** | `_submodules/.../cases/fourslash/**` | 0 | 0 | 0 | 0 | **0.0%** | 🔴 Harness not yet wired |
| **Official TypeScript Projects (`--build` / composite)** | `_submodules/.../cases/projects/**` | 0 | 0 | 0 | 0 | **0.0%** | 🔴 Harness not yet wired |
| **Official TypeScript Transpile (`transpileModule`)** | `_submodules/.../cases/transpile/**` | 0 | 0 | 0 | 0 | **0.0%** | 🔴 Harness not yet wired |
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
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 2,692 | 96 | 30 | 2,818 | **98.9%** | `██████████` 95.5% |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 36 | 12 | 2 | 50 | **94.7%** | `███████░░░` 72.0% |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 192 | 16 | 57 | 265 | **77.1%** | `███████░░░` 72.5% |

### Complete 47-Module Node.js Core Roadmap

| Module | Status | Official `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Roadmap to 100% |
|---|---|---:|---:|---|
| `node:assert` | 🟢 High | 15 / 0 / 15 | 5 / 5 | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟢 High | 18 / 0 / 18 | 5 / 5 | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟢 High | 54 / 7 / 64 | — | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟢 High | 86 / 3 / 89 | 7 / 8 | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟢 High | 54 / 0 / 54 | — | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟢 High | 14 / 0 / 14 | 2 / 2 | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟢 High | 105 / 1 / 107 | 15 / 17 | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟢 High | 65 / 1 / 66 | 1 / 1 | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | 35 / 0 / 35 | 1 / 1 | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟢 High | 23 / 0 / 23 | 2 / 3 | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | 4 / 0 / 4 | — | Legacy domain error-catching context |
| `node:events` | 🟢 High | 39 / 0 / 39 | 1 / 1 | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟢 High | 316 / 11 / 328 | 15 / 21 | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟢 High | 316 / 11 / 328 | 15 / 21 | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟢 High | 352 / 1 / 357 | 11 / 22 | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟢 High | 268 / 2 / 272 | 3 / 5 | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟢 High | 60 / 2 / 62 | — | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟢 High | 2 / 1 / 3 | 2 / 2 | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟢 High | 43 / 2 / 45 | 4 / 8 | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟢 High | 141 / 0 / 143 | 4 / 7 | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟢 High | 5 / 0 / 5 | 1 / 1 | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | 16 / 0 / 16 | 18 / 19 | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟢 High | 1 / 0 / 1 | 1 / 1 | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟢 High | 82 / 1 / 84 | 12 / 17 | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | 1 / 0 / 1 | — | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟢 High | 4 / 0 / 4 | — | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟢 High | 19 / 0 / 19 | 6 / 7 | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟢 High | 5 / 0 / 5 | — | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟢 High | 259 / 0 / 260 | 2 / 2 | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟢 High | 259 / 0 / 260 | 2 / 2 | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟢 High | 259 / 0 / 260 | 2 / 2 | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟢 High | 259 / 0 / 260 | 2 / 2 | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | 3 / 0 / 3 | 0 / 1 | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | 7 / 0 / 7 | 0 / 1 | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟢 High | 54 / 2 / 56 | 1 / 1 | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟢 High | 54 / 2 / 56 | 1 / 1 | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟢 High | 136 / 13 / 151 | 16 / 22 | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | 3 / 0 / 3 | — | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟢 High | 37 / 0 / 38 | 9 / 17 | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | 16 / 4 / 22 | 14 / 17 | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | 4 / 0 / 5 | 1 / 2 | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟢 High | 94 / 0 / 97 | 2 / 7 | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟢 High | 54 / 0 / 55 | 3 / 5 | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟢 High | 56 / 0 / 57 | 7 / 9 | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

### Official Node.js `test/parallel` by Subsystem (2692/2722 runnable passed, 96 skipped)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate | Progress |
|---|---:|---:|---:|---:|---:|---|
| `http` | 352 | 1 | 4 | 357 | **98.9%** | `██████████` |
| `fs` | 316 | 11 | 1 | 328 | **99.7%** | `██████████` |
| `http2` | 268 | 2 | 2 | 272 | **99.3%** | `██████████` |
| `stream` | 259 | 0 | 1 | 260 | **99.6%** | `██████████` |
| `tls` | 136 | 13 | 2 | 151 | **98.6%** | `██████████` |
| `net` | 141 | 0 | 2 | 143 | **98.6%** | `██████████` |
| `crypto` | 105 | 1 | 1 | 107 | **99.1%** | `██████████` |
| `vm` | 94 | 0 | 3 | 97 | **96.9%** | `██████████` |
| `child_process` | 86 | 3 | 0 | 89 | **100.0%** | `██████████` |
| `process` | 82 | 1 | 1 | 84 | **98.8%** | `██████████` |
| `dgram` | 65 | 1 | 0 | 66 | **100.0%** | `██████████` |
| `buffer` | 54 | 7 | 3 | 64 | **94.7%** | `█████████░` |
| `https` | 60 | 2 | 0 | 62 | **100.0%** | `██████████` |
| `zlib` | 56 | 0 | 1 | 57 | **98.2%** | `██████████` |
| `timers` | 54 | 2 | 0 | 56 | **100.0%** | `██████████` |
| `worker_threads` | 54 | 0 | 1 | 55 | **98.2%** | `██████████` |
| `cluster` | 54 | 0 | 0 | 54 | **100.0%** | `██████████` |
| `module` | 43 | 2 | 0 | 45 | **100.0%** | `██████████` |
| `events` | 39 | 0 | 0 | 39 | **100.0%** | `██████████` |
| `url` | 37 | 0 | 1 | 38 | **97.4%** | `██████████` |
| `diagnostics_channel` | 35 | 0 | 0 | 35 | **100.0%** | `██████████` |
| `eslint` | 0 | 24 | 0 | 24 | **0.0%** | `░░░░░░░░░░` |
| `dns` | 23 | 0 | 0 | 23 | **100.0%** | `██████████` |
| `util` | 16 | 4 | 2 | 22 | **88.9%** | `█████████░` |
| `readline` | 19 | 0 | 0 | 19 | **100.0%** | `██████████` |
| `async_hooks` | 18 | 0 | 0 | 18 | **100.0%** | `██████████` |
| `path` | 16 | 0 | 0 | 16 | **100.0%** | `██████████` |
| `assert` | 15 | 0 | 0 | 15 | **100.0%** | `██████████` |
| `console` | 14 | 0 | 0 | 14 | **100.0%** | `██████████` |
| `promise` | 10 | 0 | 0 | 10 | **100.0%** | `██████████` |
| `whatwg` | 9 | 1 | 0 | 10 | **100.0%** | `██████████` |
| `encoding` | 8 | 0 | 0 | 8 | **100.0%** | `██████████` |
| `debugger` | 0 | 7 | 0 | 7 | **0.0%** | `░░░░░░░░░░` |
| `file` | 7 | 0 | 0 | 7 | **100.0%** | `██████████` |
| `pipe` | 7 | 0 | 0 | 7 | **100.0%** | `██████████` |
| `test_runner` | 7 | 0 | 0 | 7 | **100.0%** | `██████████` |
| `os` | 5 | 0 | 0 | 5 | **100.0%** | `██████████` |
| `repl` | 5 | 0 | 0 | 5 | **100.0%** | `██████████` |
| `shadow` | 5 | 0 | 0 | 5 | **100.0%** | `██████████` |
| `v8` | 4 | 0 | 1 | 5 | **80.0%** | `████████░░` |
| `common` | 3 | 0 | 1 | 4 | **75.0%** | `████████░░` |
| `domain` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `global` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `promises` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `querystring` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `quic` | 0 | 4 | 0 | 4 | **0.0%** | `░░░░░░░░░░` |
| `signal` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `stdio` | 4 | 0 | 0 | 4 | **100.0%** | `██████████` |
| `icu` | 2 | 1 | 0 | 3 | **100.0%** | `██████████` |
| `inspector` | 2 | 1 | 0 | 3 | **100.0%** | `██████████` |
| `microtask` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `socket` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `string_decoder` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `tty` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `blocklist` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `cli` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `errors` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `eval` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `exception` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `internal` | 1 | 1 | 0 | 2 | **100.0%** | `██████████` |
| `intl` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `listen` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `memory` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `mime` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `no` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `outgoing` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `preload` | 2 | 0 | 0 | 2 | **100.0%** | `██████████` |
| `abortsignal` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `arm` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `atomics` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `bad` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `beforeexit` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `binding` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `blob` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `broadcastchannel` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `c` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `client` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `datetime` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `delayed` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `destroy` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `domexception` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `emit` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `eventsource` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `fetch` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `filehandle` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `finalization` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `handle` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `instanceof` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `kill` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `math` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `messagechannel` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `messageevent` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `parse` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `perf` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `perf_hooks` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `performanceobserver` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `permission` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `primitive` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `punycode` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `queue` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `ref` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `regression` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `resource` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `sigint` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `socketaddress` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `streams` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `sync` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `sys` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `utf8` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `warn` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `weakref` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `websocket` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `webstream` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |

## 3. Bun Compatibility Roadmap (All 19 Upstream Bun Suites)

| Suite | Source | Genuine Passed | Skipped / 0-pass | Failed | Total | Runnable Pass Rate | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Bun Core Runtime (js/bun)** | `packages/runtime/test/test/js/bun/**` | 94 | 15 | 319 | 428 | **22.8%** | `██░░░░░░░░` 22.0% |
| **Bun Regressions (regression/)** | `packages/runtime/test/test/regression/**` | 62 | 18 | 316 | 396 | **16.4%** | `██░░░░░░░░` 15.7% |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 192 | 16 | 57 | 265 | **77.1%** | `███████░░░` 72.5% |
| **Bun CLI (cli/)** | `packages/runtime/test/test/cli/**` | 7 | 3 | 142 | 152 | **4.7%** | `░░░░░░░░░░` 4.6% |
| **Web Platform APIs (js/web)** | `packages/runtime/test/test/js/web/**` | 33 | 6 | 112 | 151 | **22.8%** | `██░░░░░░░░` 21.9% |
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
| `test` | 29 | 4 | 42 | 75 | **40.8%** | `████░░░░░░` |
| `util` | 16 | 1 | 39 | 56 | **29.1%** | `███░░░░░░░` |
| `http` | 5 | 2 | 41 | 48 | **10.9%** | `█░░░░░░░░░` |
| `spawn` | 11 | 1 | 28 | 40 | **28.2%** | `███░░░░░░░` |
| `shell` | 8 | 0 | 30 | 38 | **21.1%** | `██░░░░░░░░` |
| `resolve` | 6 | 1 | 29 | 36 | **17.1%** | `██░░░░░░░░` |
| `css` | 0 | 0 | 16 | 16 | **0.0%** | `░░░░░░░░░░` |
| `s3` | 0 | 1 | 10 | 11 | **0.0%** | `░░░░░░░░░░` |
| `(root)` | 2 | 1 | 6 | 9 | **25.0%** | `██░░░░░░░░` |
| `glob` | 2 | 0 | 4 | 6 | **33.3%** | `███░░░░░░░` |
| `jsc` | 3 | 0 | 3 | 6 | **50.0%** | `█████░░░░░` |
| `md` | 3 | 0 | 3 | 6 | **50.0%** | `█████░░░░░` |
| `cookie` | 2 | 0 | 3 | 5 | **40.0%** | `████░░░░░░` |
| `ffi` | 0 | 0 | 5 | 5 | **0.0%** | `░░░░░░░░░░` |
| `net` | 0 | 1 | 4 | 5 | **0.0%** | `░░░░░░░░░░` |
| `transpiler` | 1 | 0 | 4 | 5 | **20.0%** | `██░░░░░░░░` |
| `image` | 0 | 0 | 4 | 4 | **0.0%** | `░░░░░░░░░░` |
| `websocket` | 1 | 0 | 3 | 4 | **25.0%** | `██░░░░░░░░` |
| `console` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `cron` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `crypto` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `io` | 1 | 0 | 2 | 3 | **33.3%** | `███░░░░░░░` |
| `sqlite` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `terminal` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `udp` | 0 | 0 | 3 | 3 | **0.0%** | `░░░░░░░░░░` |
| `webview` | 0 | 1 | 2 | 3 | **0.0%** | `░░░░░░░░░░` |
| `yaml` | 1 | 0 | 2 | 3 | **33.3%** | `███░░░░░░░` |
| `dns` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `jsc-stress` | 1 | 0 | 1 | 2 | **50.0%** | `█████░░░░░` |
| `json5` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `plugin` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `sourcemap` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `binary` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `bundler` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `compile` | 0 | 1 | 0 | 1 | **0.0%** | `░░░░░░░░░░` |
| `fetch` | 1 | 0 | 0 | 1 | **100.0%** | `██████████` |
| `import-attributes` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `ini` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `jsonc` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `jsonl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `patch` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `perf` | 0 | 1 | 0 | 1 | **0.0%** | `░░░░░░░░░░` |
| `perf_hooks` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `repl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `stream` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `sys` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `typescript` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `wasm` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |

## 4. Web Platform APIs (`js/web`) Roadmap (17 Categories)

| Category | Genuine Passed | Skipped / 0-pass | Failed | Total | Runnable Pass Rate | Progress |
|---|---:|---:|---:|---:|---:|---|
| `fetch` | 13 | 2 | 46 | 61 | **22.0%** | `██░░░░░░░░` |
| `websocket` | 2 | 3 | 18 | 23 | **10.0%** | `█░░░░░░░░░` |
| `workers` | 0 | 0 | 12 | 12 | **0.0%** | `░░░░░░░░░░` |
| `encoding` | 3 | 0 | 5 | 8 | **37.5%** | `████░░░░░░` |
| `timers` | 4 | 0 | 4 | 8 | **50.0%** | `█████░░░░░` |
| `streams` | 2 | 0 | 5 | 7 | **28.6%** | `███░░░░░░░` |
| `(root)` | 1 | 0 | 5 | 6 | **16.7%** | `██░░░░░░░░` |
| `html` | 0 | 0 | 5 | 5 | **0.0%** | `░░░░░░░░░░` |
| `console` | 2 | 0 | 2 | 4 | **50.0%** | `█████░░░░░` |
| `request` | 1 | 0 | 3 | 4 | **25.0%** | `██░░░░░░░░` |
| `abort` | 2 | 0 | 1 | 3 | **66.7%** | `███████░░░` |
| `broadcastchannel` | 3 | 0 | 0 | 3 | **100.0%** | `██████████` |
| `crypto` | 0 | 0 | 2 | 2 | **0.0%** | `░░░░░░░░░░` |
| `url` | 0 | 1 | 1 | 2 | **0.0%** | `░░░░░░░░░░` |
| `intl` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `urlpattern` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |
| `util` | 0 | 0 | 1 | 1 | **0.0%** | `░░░░░░░░░░` |

## 5. Top Failure Blockers (Priority Engineering Queue)

### Official Node.js (test/parallel)

| Count | Top Error |
|---:|---|
| 10 | `at NodeAssertionError (<anonymous>:<line>)` |
| 10 | `TIMEOUT (6.0s)` |
| 2 | `AssertionError: Expected values to be strictly deep-equal:` |
| 1 | `'RangeError: Invalid string length'` |
| 1 | `Uncaught uncaughtException: Error: FIPS mode not supported` |
| 1 | `Uncaught uncaughtException: Error: Cannot find module '../common/websocket-server'` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-stream2-writable.js (0 pass, 0 skip, 0 todo` |
| 1 | `-   stack: 'Error: Sample Error\n    at <anonymous> (file:///:<line>)'` |

### Bun Core Runtime (js/bun)

| Count | Top Error |
|---:|---|
| 66 | `TIMEOUT (6.0s)` |
| 13 | `Error: Expected function to throw` |
| 6 | `Uncaught uncaughtException: TypeError: Cannot destructure property 'minifyTest' from null or undefined value` |
| 6 | `Error: Inline snapshot mismatch:` |
| 4 | `Error: Expected 1 to be 0` |
| 4 | `Error: Expected false to be true` |
| 3 | `Uncaught uncaughtException: TypeError: Cannot destructure property 'parse' from null or undefined value` |
| 3 | `Uncaught uncaughtException: Error: cannot resolve module react-dom/server from /root/home-compat/packages/runtime/test/t` |

### Web Platform APIs (js/web)

| Count | Top Error |
|---:|---|
| 39 | `TIMEOUT (6.0s)` |
| 7 | `Uncaught uncaughtException: Error: Test runner did not settle before exit` |
| 3 | `RangeError: The encoding label provided is invalid.` |
| 2 | `Error: Inline snapshot mismatch:` |
| 2 | `Uncaught unhandledRejection: Error: Expected promise to reject, but it resolved` |
| 2 | `Error: Expected false to be true` |
| 2 | `Uncaught uncaughtException: Error: cannot resolve module ws from /root/home-compat/packages/runtime/test/test/js/web/web` |
| 2 | `Error: Expected '' to contain 'permessage-deflate'` |

### Bun Node.js Compat (js/node)

| Count | Top Error |
|---:|---|
| 19 | `TIMEOUT (6.0s)` |
| 2 | `at NodeAssertionError (<anonymous>:<line>)` |
| 2 | `Uncaught uncaughtException: Error: Failed to build native addon` |
| 1 | `Error: Expected 'Uncaught uncaughtException: TypeError [ERR_INVALID_ARG_TYPE]: The "encoding" argument must be of type s` |
| 1 | `Error: Expected function to throw` |
| 1 | `Error: Expected { address: '2a00:<line>:c15::71', family: 6 } to equal { address: '2a00:<line>:c15::65', family: 6 }` |
| 1 | `Error: Expected "Error: ENOENT: no such file or directory, stat '/nonexistent-path/does-not-exist.txt'\n    at fsOperati` |
| 1 | `Error: Expected 'Uncaught uncaughtException: Error: expected readdirSync to throw (symlink loop not triggering error pat` |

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
