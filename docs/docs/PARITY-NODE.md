---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-27 12:13 UTC against commit `81368703c` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **74.2%** runnable pass rate (2,227 / 3,000 runnable tests) · **71.1%** overall 100%-denominator progress (2,227 / 3,133 total, 133 skipped) `███████░░░`
>
> **Core API Export Surface (v26.13.1):** **100.0%** (1,243 / 1,243 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 2,113 | 104 | 601 | 2,818 | **77.9%** | `███████░░░` **75.0%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 25 | 12 | 13 | 50 | **65.8%** | `█████░░░░░` **50.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 89 | 17 | 159 | 265 | **35.9%** | `███░░░░░░░` **33.6%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟡 Partial | **100.0%** (21/21) | 13 / 0 / 15 | 4 / 5 | **85.0%** | `████████░░` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟢 High | **100.0%** (7/7) | 18 / 0 / 18 | 3 / 5 | **91.3%** | `█████████░` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟡 Partial | **100.0%** (14/14) | 49 / 7 / 64 | — | **86.0%** | `█████████░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | **100.0%** (8/8) | 58 / 3 / 89 | 0 / 8 | **61.7%** | `██████░░░░` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟡 Partial | **100.0%** (13/13) | 34 / 1 / 54 | — | **64.2%** | `██████░░░░` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟢 High | **100.0%** (25/25) | 14 / 0 / 14 | 2 / 2 | **100.0%** | `██████████` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (236/236) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | **100.0%** (73/73) | 81 / 0 / 107 | 6 / 17 | **70.2%** | `███████░░░` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟢 High | **100.0%** (2/2) | 59 / 4 / 66 | 0 / 1 | **95.2%** | `██████████` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | **100.0%** (8/8) | 35 / 0 / 35 | 0 / 1 | **97.2%** | `██████████` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟡 Partial | **100.0%** (50/50) | 22 / 0 / 23 | 1 / 3 | **88.5%** | `█████████░` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | **100.0%** (4/4) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Legacy domain error-catching context |
| `node:events` | 🟢 High | **100.0%** (15/15) | 38 / 0 / 39 | 0 / 1 | **95.0%** | `██████████` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟡 Partial | **100.0%** (104/104) | 274 / 10 / 328 | 8 / 21 | **83.7%** | `████████░░` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟡 Partial | **100.0%** (33/33) | 274 / 10 / 328 | 8 / 21 | **83.7%** | `████████░░` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟡 Partial | **100.0%** (24/24) | 282 / 2 / 357 | 7 / 22 | **76.9%** | `████████░░` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟡 Partial | **100.0%** (11/11) | 176 / 2 / 272 | 0 / 5 | **64.0%** | `██████░░░░` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟢 High | **100.0%** (6/6) | 55 / 4 / 62 | — | **94.8%** | `█████████░` | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟡 Partial | **100.0%** (9/9) | 1 / 1 / 3 | 0 / 2 | **25.0%** | `██░░░░░░░░` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | **100.0%** (19/19) | 32 / 2 / 45 | 2 / 8 | **66.7%** | `███████░░░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟡 Partial | **100.0%** (16/16) | 114 / 2 / 143 | 1 / 7 | **77.7%** | `████████░░` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟡 Partial | **100.0%** (23/23) | 5 / 0 / 5 | 0 / 1 | **83.3%** | `████████░░` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 15 / 19 | **91.2%** | `█████████░` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟢 High | **100.0%** (15/15) | 1 / 0 / 1 | 1 / 1 | **100.0%** | `██████████` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | **100.0%** (68/68) | 75 / 1 / 84 | 4 / 17 | **79.8%** | `████████░░` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | **100.0%** (6/6) | 1 / 0 / 1 | — | **100.0%** | `██████████` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟢 High | **100.0%** (7/7) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟡 Partial | **100.0%** (8/8) | 14 / 0 / 19 | 3 / 7 | **65.4%** | `███████░░░` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | **100.0%** (7/7) | 2 / 0 / 5 | — | **40.0%** | `████░░░░░░` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (7/7) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟡 Partial | **100.0%** (20/20) | 186 / 0 / 260 | 1 / 2 | **71.4%** | `███████░░░` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟡 Partial | **100.0%** (6/6) | 186 / 0 / 260 | 1 / 2 | **71.4%** | `███████░░░` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟡 Partial | **100.0%** (2/2) | 186 / 0 / 260 | 1 / 2 | **71.4%** | `███████░░░` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟡 Partial | **100.0%** (18/18) | 186 / 0 / 260 | 1 / 2 | **71.4%** | `███████░░░` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 3 / 0 / 3 | 0 / 1 | **75.0%** | `████████░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 5 / 0 / 7 | 0 / 1 | **62.5%** | `██████░░░░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟢 High | **100.0%** (7/7) | 54 / 2 / 56 | 0 / 1 | **98.2%** | `██████████` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟢 High | **100.0%** (4/4) | 54 / 2 / 56 | 1 / 1 | **100.0%** | `██████████` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟡 Partial | **100.0%** (19/19) | 96 / 14 / 151 | 6 / 22 | **65.4%** | `███████░░░` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | **100.0%** (3/3) | 3 / 0 / 3 | — | **100.0%** | `██████████` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟡 Partial | **100.0%** (14/14) | 31 / 0 / 38 | 5 / 17 | **72.0%** | `███████░░░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (35/35) | 16 / 4 / 22 | 6 / 17 | **62.9%** | `██████░░░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (25/25) | 4 / 0 / 5 | 0 / 2 | **57.1%** | `██████░░░░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | **100.0%** (10/10) | 62 / 0 / 97 | 2 / 7 | **61.5%** | `██████░░░░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟡 Partial | **100.0%** (21/21) | 42 / 0 / 55 | 3 / 5 | **75.0%** | `████████░░` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | **100.0%** (55/55) | 38 / 0 / 57 | 0 / 9 | **57.6%** | `██████░░░░` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 161 | `TIMEOUT (6.0s)` |
| 86 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 39 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 21 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Missing expected exception.` |
| 13 | `_hadError: false,` |
| 9 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictly deep-equal:` |
| 8 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (==)` |
| 8 | `Uncaught uncaughtException: TypeError: Attempted to assign to readonly property.` |
| 7 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 6 | `at NodeAssertionError (<anonymous>:<line>)` |
| 5 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be ==:` |
| 5 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Rejected error did not match expected specification` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
