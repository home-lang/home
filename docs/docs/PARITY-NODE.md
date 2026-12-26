---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-26 01:07 UTC against commit `77a78b67e` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **42.0%** runnable pass rate (1,009 / 2,405 runnable tests) · **32.2%** overall 100%-denominator progress (1,009 / 3,133 total, 728 skipped) `███░░░░░░░`
>
> **Core API Export Surface (v26.13.1):** **100.0%** (1,243 / 1,243 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 940 | 693 | 1,185 | 2,818 | **44.2%** | `███░░░░░░░` **33.4%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 15 | 17 | 18 | 50 | **45.5%** | `███░░░░░░░` **30.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 54 | 18 | 193 | 265 | **21.9%** | `██░░░░░░░░` **20.4%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟡 Partial | **100.0%** (21/21) | 6 / 0 / 15 | 1 / 5 | **35.0%** | `████░░░░░░` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟡 Partial | **100.0%** (7/7) | 9 / 0 / 18 | 1 / 5 | **43.5%** | `████░░░░░░` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟡 Partial | **100.0%** (14/14) | 37 / 7 / 64 | — | **64.9%** | `██████░░░░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟡 Partial | **100.0%** (8/8) | 19 / 3 / 89 | 0 / 8 | **20.2%** | `██░░░░░░░░` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟡 Partial | **100.0%** (13/13) | 10 / 3 / 54 | — | **19.6%** | `██░░░░░░░░` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟡 Partial | **100.0%** (25/25) | 8 / 0 / 14 | 1 / 2 | **56.2%** | `██████░░░░` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (236/236) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟡 Partial | **100.0%** (73/73) | 19 / 88 / 107 | 2 / 17 | **58.3%** | `██████░░░░` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟡 Partial | **100.0%** (2/2) | 42 / 4 / 66 | 0 / 1 | **67.7%** | `███████░░░` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟡 Partial | **100.0%** (8/8) | 9 / 18 / 35 | 0 / 1 | **50.0%** | `█████░░░░░` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟡 Partial | **100.0%** (50/50) | 7 / 0 / 23 | 1 / 3 | **30.8%** | `███░░░░░░░` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟡 Partial | **100.0%** (4/4) | 1 / 1 / 4 | — | **33.3%** | `███░░░░░░░` | Legacy domain error-catching context |
| `node:events` | 🟡 Partial | **100.0%** (15/15) | 33 / 0 / 39 | 0 / 1 | **82.5%** | `████████░░` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟡 Partial | **100.0%** (104/104) | 142 / 9 / 328 | 4 / 21 | **43.5%** | `████░░░░░░` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟡 Partial | **100.0%** (33/33) | 142 / 9 / 328 | 4 / 21 | **43.5%** | `████░░░░░░` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟡 Partial | **100.0%** (24/24) | 162 / 9 / 357 | 5 / 22 | **45.3%** | `█████░░░░░` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🔴 Planned | **100.0%** (11/11) | 0 / 269 / 272 | 0 / 5 | **0.0%** | `░░░░░░░░░░` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🔴 Planned | **100.0%** (6/6) | 0 / 62 / 62 | — | — | — | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟡 Partial | **100.0%** (9/9) | 1 / 1 / 3 | 0 / 2 | **25.0%** | `██░░░░░░░░` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟡 Partial | **100.0%** (19/19) | 18 / 2 / 45 | 1 / 8 | **37.3%** | `████░░░░░░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟡 Partial | **100.0%** (16/16) | 65 / 3 / 143 | 1 / 7 | **44.9%** | `████░░░░░░` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟡 Partial | **100.0%** (23/23) | 2 / 0 / 5 | 0 / 1 | **33.3%** | `███░░░░░░░` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 15 / 19 | **91.2%** | `█████████░` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🔴 Planned | **100.0%** (15/15) | 0 / 0 / 1 | 0 / 1 | **0.0%** | `░░░░░░░░░░` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟡 Partial | **100.0%** (68/68) | 36 / 2 / 84 | 2 / 17 | **38.8%** | `████░░░░░░` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🔴 Planned | **100.0%** (6/6) | 0 / 0 / 1 | — | **0.0%** | `░░░░░░░░░░` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟡 Partial | **100.0%** (7/7) | 3 / 0 / 4 | — | **75.0%** | `████████░░` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟡 Partial | **100.0%** (8/8) | 1 / 5 / 19 | 0 / 7 | **4.8%** | `░░░░░░░░░░` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟡 Partial | **100.0%** (7/7) | 1 / 0 / 5 | — | **20.0%** | `██░░░░░░░░` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (7/7) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟡 Partial | **100.0%** (20/20) | 100 / 2 / 260 | 0 / 2 | **38.5%** | `████░░░░░░` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟡 Partial | **100.0%** (6/6) | 100 / 2 / 260 | 0 / 2 | **38.5%** | `████░░░░░░` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟡 Partial | **100.0%** (2/2) | 100 / 2 / 260 | 0 / 2 | **38.5%** | `████░░░░░░` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟡 Partial | **100.0%** (18/18) | 100 / 2 / 260 | 0 / 2 | **38.5%** | `████░░░░░░` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 2 / 0 / 3 | 0 / 1 | **50.0%** | `█████░░░░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 4 / 0 / 7 | 0 / 1 | **50.0%** | `█████░░░░░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟡 Partial | **100.0%** (7/7) | 37 / 2 / 56 | 0 / 1 | **67.3%** | `███████░░░` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟡 Partial | **100.0%** (4/4) | 37 / 2 / 56 | 0 / 1 | **67.3%** | `███████░░░` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟡 Partial | **100.0%** (19/19) | 2 / 149 / 151 | 0 / 22 | **9.5%** | `█░░░░░░░░░` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟡 Partial | **100.0%** (3/3) | 1 / 0 / 3 | — | **33.3%** | `███░░░░░░░` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟡 Partial | **100.0%** (14/14) | 23 / 0 / 38 | 4 / 17 | **54.0%** | `█████░░░░░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (35/35) | 5 / 4 / 22 | 4 / 17 | **25.7%** | `███░░░░░░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (25/25) | 4 / 0 / 5 | 0 / 2 | **57.1%** | `██████░░░░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟡 Partial | **100.0%** (10/10) | 24 / 0 / 97 | 1 / 7 | **24.0%** | `██░░░░░░░░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟡 Partial | **100.0%** (21/21) | 14 / 2 / 55 | 1 / 5 | **25.9%** | `███░░░░░░░` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟡 Partial | **100.0%** (55/55) | 16 / 1 / 57 | 0 / 9 | **24.6%** | `██░░░░░░░░` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 165 | `TIMEOUT (4.0s)` |
| 146 | `PASS <path> (0 pass, 0 skip, 0 todo)` |
| 107 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 92 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Missing expected exception` |
| 91 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 51 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 26 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Assertion failed (deepStrictEqual)` |
| 25 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 20 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Expected values to be strictEqual:` |
| 13 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Missing expected rejection` |
| 11 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Assertion failed (==)` |
| 10 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Rejected error did not match expected specification` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
