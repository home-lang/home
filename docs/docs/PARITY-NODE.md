---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-27 06:58 UTC against commit `60762a0ca` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **59.2%** runnable pass rate (1,773 / 2,996 runnable tests) · **56.6%** overall 100%-denominator progress (1,773 / 3,133 total, 137 skipped) `██████░░░░`
>
> **Core API Export Surface (v26.13.1):** **100.0%** (1,243 / 1,243 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 1,684 | 108 | 1,026 | 2,818 | **62.1%** | `██████░░░░` **59.8%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 19 | 12 | 19 | 50 | **50.0%** | `████░░░░░░` **38.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 70 | 17 | 178 | 265 | **28.2%** | `███░░░░░░░` **26.4%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟡 Partial | **100.0%** (21/21) | 7 / 0 / 15 | 2 / 5 | **45.0%** | `████░░░░░░` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟡 Partial | **100.0%** (7/7) | 17 / 0 / 18 | 3 / 5 | **87.0%** | `█████████░` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟡 Partial | **100.0%** (14/14) | 43 / 7 / 64 | — | **75.4%** | `████████░░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | **100.0%** (8/8) | 24 / 3 / 89 | 1 / 8 | **26.6%** | `███░░░░░░░` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟡 Partial | **100.0%** (13/13) | 31 / 1 / 54 | — | **58.5%** | `██████░░░░` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟡 Partial | **100.0%** (25/25) | 12 / 0 / 14 | 1 / 2 | **81.2%** | `████████░░` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (236/236) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | **100.0%** (73/73) | 54 / 0 / 107 | 2 / 17 | **45.2%** | `█████░░░░░` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟡 Partial | **100.0%** (2/2) | 50 / 4 / 66 | 0 / 1 | **80.6%** | `████████░░` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | **100.0%** (8/8) | 35 / 0 / 35 | 0 / 1 | **97.2%** | `██████████` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟡 Partial | **100.0%** (50/50) | 21 / 0 / 23 | 1 / 3 | **84.6%** | `████████░░` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | **100.0%** (4/4) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Legacy domain error-catching context |
| `node:events` | 🟢 High | **100.0%** (15/15) | 38 / 0 / 39 | 0 / 1 | **95.0%** | `██████████` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟡 Partial | **100.0%** (104/104) | 236 / 11 / 328 | 6 / 21 | **72.0%** | `███████░░░` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟡 Partial | **100.0%** (33/33) | 236 / 11 / 328 | 6 / 21 | **72.0%** | `███████░░░` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟡 Partial | **100.0%** (24/24) | 247 / 2 / 357 | 6 / 22 | **67.3%** | `███████░░░` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟡 Partial | **100.0%** (11/11) | 106 / 2 / 272 | 0 / 5 | **38.5%** | `████░░░░░░` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟡 Partial | **100.0%** (6/6) | 39 / 4 / 62 | — | **67.2%** | `███████░░░` | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟡 Partial | **100.0%** (9/9) | 1 / 1 / 3 | 0 / 2 | **25.0%** | `██░░░░░░░░` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | **100.0%** (19/19) | 21 / 2 / 45 | 1 / 8 | **43.1%** | `████░░░░░░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟡 Partial | **100.0%** (16/16) | 79 / 2 / 143 | 1 / 7 | **54.1%** | `█████░░░░░` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟡 Partial | **100.0%** (23/23) | 5 / 0 / 5 | 0 / 1 | **83.3%** | `████████░░` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 15 / 19 | **91.2%** | `█████████░` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟡 Partial | **100.0%** (15/15) | 1 / 0 / 1 | 0 / 1 | **50.0%** | `█████░░░░░` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | **100.0%** (68/68) | 58 / 1 / 84 | 4 / 17 | **62.6%** | `██████░░░░` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | **100.0%** (6/6) | 1 / 0 / 1 | — | **100.0%** | `██████████` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟡 Partial | **100.0%** (7/7) | 3 / 0 / 4 | — | **75.0%** | `████████░░` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟡 Partial | **100.0%** (8/8) | 12 / 0 / 19 | 2 / 7 | **53.8%** | `█████░░░░░` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | **100.0%** (7/7) | 1 / 0 / 5 | — | **20.0%** | `██░░░░░░░░` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (7/7) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟡 Partial | **100.0%** (20/20) | 170 / 0 / 260 | 1 / 2 | **65.3%** | `███████░░░` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟡 Partial | **100.0%** (6/6) | 170 / 0 / 260 | 1 / 2 | **65.3%** | `███████░░░` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟡 Partial | **100.0%** (2/2) | 170 / 0 / 260 | 1 / 2 | **65.3%** | `███████░░░` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟡 Partial | **100.0%** (18/18) | 170 / 0 / 260 | 1 / 2 | **65.3%** | `███████░░░` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 3 / 0 / 3 | 0 / 1 | **75.0%** | `████████░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 4 / 0 / 7 | 0 / 1 | **50.0%** | `█████░░░░░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟡 Partial | **100.0%** (7/7) | 45 / 2 / 56 | 0 / 1 | **81.8%** | `████████░░` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟡 Partial | **100.0%** (4/4) | 45 / 2 / 56 | 0 / 1 | **81.8%** | `████████░░` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟡 Partial | **100.0%** (19/19) | 56 / 17 / 151 | 3 / 22 | **38.6%** | `████░░░░░░` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | **100.0%** (3/3) | 3 / 0 / 3 | — | **100.0%** | `██████████` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟡 Partial | **100.0%** (14/14) | 28 / 0 / 38 | 5 / 17 | **66.0%** | `███████░░░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (35/35) | 8 / 4 / 22 | 5 / 17 | **37.1%** | `████░░░░░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (25/25) | 4 / 0 / 5 | 0 / 2 | **57.1%** | `██████░░░░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | **100.0%** (10/10) | 58 / 0 / 97 | 2 / 7 | **57.7%** | `██████░░░░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟡 Partial | **100.0%** (21/21) | 33 / 0 / 55 | 2 / 5 | **58.3%** | `██████░░░░` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | **100.0%** (55/55) | 34 / 0 / 57 | 0 / 9 | **51.5%** | `█████░░░░░` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 187 | `TIMEOUT (6.0s)` |
| 114 | `at NodeAssertionError (<anonymous>:<line>)` |
| 95 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 24 | `_hadError: false,` |
| 16 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (deepStrictEqual)` |
| 15 | `at AssertionError (<anonymous>:<line>)` |
| 12 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 12 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (==)` |
| 12 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 9 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Rejected error did not match expected specification` |
| 9 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Missing expected exception.` |
| 9 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be ==:` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
