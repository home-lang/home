---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-28 06:13 UTC against commit `3cf23c6b9` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **90.7%** runnable pass rate (2,730 / 3,010 runnable tests) · **87.1%** overall 100%-denominator progress (2,730 / 3,133 total, 123 skipped) `█████████░`
>
> **Core API Export Surface (v26.13.1):** **100.0%** (1,243 / 1,243 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 2,558 | 95 | 165 | 2,818 | **93.9%** | `█████████░` **90.8%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 29 | 12 | 9 | 50 | **76.3%** | `██████░░░░` **58.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 143 | 16 | 106 | 265 | **57.4%** | `█████░░░░░` **54.0%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟢 High | **100.0%** (21/21) | 14 / 0 / 15 | 4 / 5 | **90.0%** | `█████████░` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟡 Partial | **100.0%** (7/7) | 17 / 0 / 18 | 3 / 5 | **87.0%** | `█████████░` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟢 High | **100.0%** (14/14) | 52 / 7 / 64 | — | **91.2%** | `█████████░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | **100.0%** (8/8) | 76 / 3 / 89 | 3 / 8 | **84.0%** | `████████░░` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟢 High | **100.0%** (13/13) | 52 / 0 / 54 | — | **96.3%** | `██████████` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟢 High | **100.0%** (25/25) | 14 / 0 / 14 | 2 / 2 | **100.0%** | `██████████` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (236/236) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | **100.0%** (73/73) | 96 / 0 / 107 | 12 / 17 | **87.1%** | `█████████░` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟢 High | **100.0%** (2/2) | 63 / 1 / 66 | 1 / 1 | **97.0%** | `██████████` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | **100.0%** (8/8) | 35 / 0 / 35 | 0 / 1 | **97.2%** | `██████████` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟢 High | **100.0%** (50/50) | 23 / 0 / 23 | 1 / 3 | **92.3%** | `█████████░` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | **100.0%** (4/4) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Legacy domain error-catching context |
| `node:events` | 🟢 High | **100.0%** (15/15) | 39 / 0 / 39 | 1 / 1 | **100.0%** | `██████████` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟢 High | **100.0%** (104/104) | 308 / 11 / 328 | 11 / 21 | **94.9%** | `█████████░` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟢 High | **100.0%** (33/33) | 308 / 11 / 328 | 11 / 21 | **94.9%** | `█████████░` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟢 High | **100.0%** (24/24) | 347 / 1 / 357 | 8 / 22 | **94.2%** | `█████████░` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟢 High | **100.0%** (11/11) | 261 / 2 / 272 | 1 / 5 | **95.3%** | `██████████` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟢 High | **100.0%** (6/6) | 60 / 2 / 62 | — | **100.0%** | `██████████` | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟢 High | **100.0%** (9/9) | 2 / 1 / 3 | 2 / 2 | **100.0%** | `██████████` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | **100.0%** (19/19) | 42 / 2 / 45 | 3 / 8 | **88.2%** | `█████████░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟢 High | **100.0%** (16/16) | 135 / 0 / 143 | 3 / 7 | **92.0%** | `█████████░` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟢 High | **100.0%** (23/23) | 5 / 0 / 5 | 1 / 1 | **100.0%** | `██████████` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 17 / 19 | **97.1%** | `██████████` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟢 High | **100.0%** (15/15) | 1 / 0 / 1 | 1 / 1 | **100.0%** | `██████████` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | **100.0%** (68/68) | 82 / 1 / 84 | 7 / 17 | **89.9%** | `█████████░` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | **100.0%** (6/6) | 1 / 0 / 1 | — | **100.0%** | `██████████` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟡 Partial | **100.0%** (7/7) | 3 / 0 / 4 | — | **75.0%** | `████████░░` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟡 Partial | **100.0%** (8/8) | 18 / 0 / 19 | 4 / 7 | **84.6%** | `████████░░` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | **100.0%** (7/7) | 2 / 0 / 5 | — | **40.0%** | `████░░░░░░` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (7/7) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟢 High | **100.0%** (20/20) | 236 / 0 / 260 | 1 / 2 | **90.5%** | `█████████░` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟢 High | **100.0%** (6/6) | 236 / 0 / 260 | 1 / 2 | **90.5%** | `█████████░` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟢 High | **100.0%** (2/2) | 236 / 0 / 260 | 1 / 2 | **90.5%** | `█████████░` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟢 High | **100.0%** (18/18) | 236 / 0 / 260 | 1 / 2 | **90.5%** | `█████████░` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 3 / 0 / 3 | 0 / 1 | **75.0%** | `████████░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 7 / 0 / 7 | 0 / 1 | **87.5%** | `█████████░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟢 High | **100.0%** (7/7) | 54 / 2 / 56 | 0 / 1 | **98.2%** | `██████████` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟢 High | **100.0%** (4/4) | 54 / 2 / 56 | 1 / 1 | **100.0%** | `██████████` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟡 Partial | **100.0%** (19/19) | 129 / 13 / 151 | 11 / 22 | **89.2%** | `█████████░` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | **100.0%** (3/3) | 3 / 0 / 3 | — | **100.0%** | `██████████` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟢 High | **100.0%** (14/14) | 36 / 0 / 38 | 9 / 17 | **90.0%** | `█████████░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (35/35) | 14 / 4 / 22 | 8 / 17 | **62.9%** | `██████░░░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (25/25) | 4 / 0 / 5 | 0 / 2 | **57.1%** | `██████░░░░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | **100.0%** (10/10) | 73 / 0 / 97 | 2 / 7 | **72.1%** | `███████░░░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟢 High | **100.0%** (21/21) | 52 / 0 / 55 | 3 / 5 | **91.7%** | `█████████░` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | **100.0%** (55/55) | 49 / 0 / 57 | 7 / 9 | **84.8%** | `████████░░` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 71 | `TIMEOUT (6.0s)` |
| 25 | `at NodeAssertionError (<anonymous>:<line>)` |
| 5 | `at AssertionError (<anonymous>:<line>)` |
| 4 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 3 | `NOTE: The test started as a child_process using these flags: [ '--experimental-stream-iter' ] Use NODE_SKIP_FLAG_CHECK t` |
| 3 | `Uncaught uncaughtException: Error: Decompression failed: invalid Brotli metablock` |
| 2 | `Uncaught uncaughtException: Error: error:1E08010C:DECODER routines::unsupported` |
| 1 | `Error: This error originated either by throwing inside of an async function without a catch block, or by rejecting a pro` |
| 1 | `Uncaught uncaughtException: TypeError: Receiver should be a typed array view` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-child-process-detached.js (0 pass, 0 skip, ` |
| 1 | `TypeError: The "val" argument must be of type boolean. Received type number (1)` |
| 1 | `Uncaught uncaughtException: Error: cannot emit module /root/home-compat/packages/runtime/test/test/js/node/test/fixtures` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
