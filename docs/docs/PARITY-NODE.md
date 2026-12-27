---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-27 15:02 UTC against commit `592553f8f` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **79.5%** runnable pass rate (2,385 / 3,000 runnable tests) · **76.1%** overall 100%-denominator progress (2,385 / 3,133 total, 133 skipped) `████████░░`
>
> **Core API Export Surface (v26.13.1):** **100.0%** (1,243 / 1,243 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 2,255 | 104 | 459 | 2,818 | **83.1%** | `████████░░` **80.0%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 24 | 12 | 14 | 50 | **63.2%** | `█████░░░░░` **48.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 106 | 17 | 142 | 265 | **42.7%** | `████░░░░░░` **40.0%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟡 Partial | **100.0%** (21/21) | 13 / 0 / 15 | 4 / 5 | **85.0%** | `████████░░` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟢 High | **100.0%** (7/7) | 18 / 0 / 18 | 3 / 5 | **91.3%** | `█████████░` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟢 High | **100.0%** (14/14) | 52 / 7 / 64 | — | **91.2%** | `█████████░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | **100.0%** (8/8) | 71 / 3 / 89 | 1 / 8 | **76.6%** | `████████░░` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟡 Partial | **100.0%** (13/13) | 37 / 1 / 54 | — | **69.8%** | `███████░░░` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟢 High | **100.0%** (25/25) | 14 / 0 / 14 | 2 / 2 | **100.0%** | `██████████` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (236/236) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | **100.0%** (73/73) | 93 / 0 / 107 | 11 / 17 | **83.9%** | `████████░░` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟢 High | **100.0%** (2/2) | 59 / 4 / 66 | 0 / 1 | **95.2%** | `██████████` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | **100.0%** (8/8) | 35 / 0 / 35 | 0 / 1 | **97.2%** | `██████████` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟡 Partial | **100.0%** (50/50) | 22 / 0 / 23 | 1 / 3 | **88.5%** | `█████████░` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | **100.0%** (4/4) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Legacy domain error-catching context |
| `node:events` | 🟢 High | **100.0%** (15/15) | 38 / 0 / 39 | 0 / 1 | **95.0%** | `██████████` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟡 Partial | **100.0%** (104/104) | 283 / 10 / 328 | 11 / 21 | **87.2%** | `█████████░` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟡 Partial | **100.0%** (33/33) | 283 / 10 / 328 | 11 / 21 | **87.2%** | `█████████░` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟡 Partial | **100.0%** (24/24) | 306 / 2 / 357 | 7 / 22 | **83.2%** | `████████░░` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟡 Partial | **100.0%** (11/11) | 203 / 2 / 272 | 0 / 5 | **73.8%** | `███████░░░` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟢 High | **100.0%** (6/6) | 56 / 4 / 62 | — | **96.6%** | `██████████` | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟡 Partial | **100.0%** (9/9) | 1 / 1 / 3 | 0 / 2 | **25.0%** | `██░░░░░░░░` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | **100.0%** (19/19) | 32 / 2 / 45 | 2 / 8 | **66.7%** | `███████░░░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟡 Partial | **100.0%** (16/16) | 120 / 2 / 143 | 2 / 7 | **82.4%** | `████████░░` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟢 High | **100.0%** (23/23) | 5 / 0 / 5 | 1 / 1 | **100.0%** | `██████████` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 15 / 19 | **91.2%** | `█████████░` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟢 High | **100.0%** (15/15) | 1 / 0 / 1 | 1 / 1 | **100.0%** | `██████████` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | **100.0%** (68/68) | 75 / 1 / 84 | 5 / 17 | **80.8%** | `████████░░` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | **100.0%** (6/6) | 1 / 0 / 1 | — | **100.0%** | `██████████` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟢 High | **100.0%** (7/7) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟡 Partial | **100.0%** (8/8) | 16 / 0 / 19 | 3 / 7 | **73.1%** | `███████░░░` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | **100.0%** (7/7) | 2 / 0 / 5 | — | **40.0%** | `████░░░░░░` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (7/7) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟡 Partial | **100.0%** (20/20) | 205 / 0 / 260 | 1 / 2 | **78.6%** | `████████░░` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟡 Partial | **100.0%** (6/6) | 205 / 0 / 260 | 1 / 2 | **78.6%** | `████████░░` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟡 Partial | **100.0%** (2/2) | 205 / 0 / 260 | 1 / 2 | **78.6%** | `████████░░` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟡 Partial | **100.0%** (18/18) | 205 / 0 / 260 | 1 / 2 | **78.6%** | `████████░░` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 3 / 0 / 3 | 0 / 1 | **75.0%** | `████████░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 5 / 0 / 7 | 0 / 1 | **62.5%** | `██████░░░░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟢 High | **100.0%** (7/7) | 54 / 2 / 56 | 0 / 1 | **98.2%** | `██████████` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟢 High | **100.0%** (4/4) | 54 / 2 / 56 | 1 / 1 | **100.0%** | `██████████` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟡 Partial | **100.0%** (19/19) | 107 / 14 / 151 | 7 / 22 | **73.1%** | `███████░░░` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | **100.0%** (3/3) | 3 / 0 / 3 | — | **100.0%** | `██████████` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟡 Partial | **100.0%** (14/14) | 33 / 0 / 38 | 6 / 17 | **78.0%** | `████████░░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (35/35) | 16 / 4 / 22 | 8 / 17 | **68.6%** | `███████░░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (25/25) | 4 / 0 / 5 | 0 / 2 | **57.1%** | `██████░░░░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | **100.0%** (10/10) | 66 / 0 / 97 | 2 / 7 | **65.4%** | `███████░░░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟡 Partial | **100.0%** (21/21) | 42 / 0 / 55 | 3 / 5 | **75.0%** | `████████░░` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | **100.0%** (55/55) | 38 / 0 / 57 | 0 / 9 | **57.6%** | `██████░░░░` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 143 | `TIMEOUT (6.0s)` |
| 51 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 25 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 7 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: function should not have been called at <anonymous>:<line>` |
| 6 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Missing expected exception.` |
| 6 | `_hadError: false,` |
| 6 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 5 | `at NodeAssertionError (<anonymous>:<line>)` |
| 5 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictly deep-equal:` |
| 5 | `authorizationError: null,` |
| 5 | `home-tool (zig-js): Error: Expected values to be strictly deep-equal:` |
| 4 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (==)` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
