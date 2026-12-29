---
title: Node.js Compatibility
description: Live Node.js compatibility pass rates across the official Node.js test suite and all 48 core built-in modules.
---

# Node.js Compatibility

_Automatically updated on 2026-12-29 18:03 UTC against commit `cc9c02e91` (`zig-js@0.2.4`) from the official `nodejs/node` (`test/parallel`, `test/sequential`) and Bun `js/node` test suites._

> **Overall Node.js Test Parity:** **96.9%** runnable pass rate (2,917 / 3,009 runnable tests) · **93.1%** overall 100%-denominator progress (2,917 / 3,133 total, 124 skipped) `█████████░`
>
> **Core API Export Surface (v22.18.0):** **100.0%** (1,213 / 1,213 core exports across 53 `node:*` modules) `██████████`

See the cross-ecosystem dashboard in [Compatibility & 100% Coverage Roadmap](/docs/COMPATIBILITY_STATUS).

## Test Suite Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass % | Overall Progress |
|---|---|---:|---:|---:|---:|---:|---|
| **Official Node.js (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 2,690 | 96 | 32 | 2,818 | **98.8%** | `██████████` **95.5%** |
| **Official Node.js (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 36 | 12 | 2 | 50 | **94.7%** | `███████░░░` **72.0%** |
| **Bun Node.js Compat (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 191 | 16 | 58 | 265 | **76.7%** | `███████░░░` **72.1%** |

## Core Built-in Modules (48 Modules)

| Module | Status | API Surface % | `test/parallel` (Pass / Skip / Total) | Bun `js/node` (Pass / Total) | Runnable Pass % | Progress | Notes |
|---|---|---:|---:|---:|---:|---|---|
| `node:assert` | 🟢 High | **100.0%** (21/21) | 15 / 0 / 15 | 5 / 5 | **100.0%** | `██████████` | Complete strict/deepEqual/AssertionError error-code parity |
| `node:async_hooks` | 🟢 High | **100.0%** (7/7) | 18 / 0 / 18 | 5 / 5 | **100.0%** | `██████████` | AsyncResource lifecycle hooks & AsyncLocalStorage.disable() |
| `node:buffer` | 🟢 High | **100.0%** (14/14) | 53 / 7 / 64 | — | **93.0%** | `█████████░` | Full Node error-code validation & edge encoding/indexOf specs |
| `node:child_process` | 🟢 High | **100.0%** (8/8) | 86 / 3 / 89 | 7 / 8 | **98.9%** | `██████████` | IPC channels (fork send/message), detached stdio & signal races |
| `node:cluster` | 🟢 High | **100.0%** (13/13) | 54 / 0 / 54 | — | **100.0%** | `██████████` | Multi-worker process clustering & shared socket dispatch |
| `node:console` | 🟢 High | **100.0%** (25/25) | 14 / 0 / 14 | 2 / 2 | **100.0%** | `██████████` | Custom Console formatting, colors, inspect options & TTY width |
| `node:constants` | 🟢 High | **100.0%** (235/235) | — | — | — | — | POSIX errno/fs flags verified via native_constants.mjs; crypto/zlib constants partial |
| `node:crypto` | 🟢 High | **100.0%** (67/67) | 105 / 1 / 107 | 15 / 17 | **97.6%** | `██████████` | OpenSSL-compat ciphers, sign/verify RSA/EC/Ed25519, X509, DH |
| `node:dgram` | 🟢 High | **100.0%** (2/2) | 65 / 1 / 66 | 1 / 1 | **100.0%** | `██████████` | Native UDP sockets (createSocket, bind, send, multicast) |
| `node:diagnostics_channel` | 🟢 High | **100.0%** (6/6) | 35 / 0 / 35 | 1 / 1 | **100.0%** | `██████████` | TracingChannel async store binding & built-in hooks |
| `node:dns` | 🟢 High | **100.0%** (50/50) | 23 / 0 / 23 | 2 / 3 | **96.2%** | `██████████` | Full c-ares / native record resolvers (resolve4/6/MX/TXT/SRV/Resolver) |
| `node:domain` | 🟢 High | **100.0%** (4/4) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Legacy domain error-catching context |
| `node:events` | 🟢 High | **100.0%** (15/15) | 39 / 0 / 39 | 1 / 1 | **100.0%** | `██████████` | EventEmitter errorMonitor, captureRejections, maxListeners warnings |
| `node:fs` | 🟢 High | **100.0%** (105/105) | 316 / 11 / 328 | 15 / 21 | **98.5%** | `██████████` | ReadStream/WriteStream, fs.watch/watchFile, FileHandle, full errno parity |
| `node:fs/promises` | 🟢 High | **100.0%** (32/32) | 316 / 11 / 328 | 15 / 21 | **98.5%** | `██████████` | FileHandle async methods, glob(), watch() async iterator (shares `fs` suite) |
| `node:http` | 🟢 High | **100.0%** (19/19) | 353 / 1 / 357 | 11 / 22 | **96.6%** | `██████████` | Streaming keep-alive parser, chunked trailers, upgrade/CONNECT, raw sockets |
| `node:http2` | 🟢 High | **100.0%** (11/11) | 268 / 2 / 272 | 3 / 5 | **98.5%** | `██████████` | HTTP/2 framing, multiplexing, HPACK, server/client sessions |
| `node:https` | 🟢 High | **100.0%** (6/6) | 59 / 2 / 62 | — | **98.3%** | `██████████` | TLS-wrapped HTTP server/client with custom certs & SNI (skips until TLS/OpenSSL) |
| `node:inspector` | 🟢 High | **100.0%** (7/7) | 2 / 1 / 3 | 2 / 2 | **100.0%** | `██████████` | V8/CDT debugging protocol session & profiler |
| `node:module` | 🟢 High | **100.0%** (19/19) | 43 / 2 / 45 | 4 / 8 | **92.2%** | `█████████░` | register(), compile cache, findPackageJSON, full ESM/CJS interop |
| `node:net` | 🟢 High | **100.0%** (15/15) | 141 / 0 / 143 | 4 / 7 | **96.7%** | `██████████` | Native TCP Server/Socket (createServer, createConnection, IPC pipes) |
| `node:os` | 🟢 High | **100.0%** (23/23) | 5 / 0 / 5 | 1 / 1 | **100.0%** | `██████████` | Native priority, userInfo edge options, Windows compat |
| `node:path` | 🟢 High | **100.0%** (16/16) | 16 / 0 / 16 | 18 / 19 | **100.0%** | `██████████` | Full win32 path surface (relative/resolve/parse/format/matchesGlob) |
| `node:perf_hooks` | 🟢 High | **100.0%** (11/11) | 1 / 0 / 1 | 1 / 1 | **100.0%** | `██████████` | PerformanceObserver, monitorEventLoopDelay, histogram |
| `node:process` | 🟢 High | **100.0%** (67/67) | 83 / 1 / 84 | 13 / 17 | **97.0%** | `██████████` | Full stdio TTY/pipe streams, warnings, POSIX signals, hrtime/dlopen |
| `node:punycode` | 🟢 High | **100.0%** (6/6) | 1 / 0 / 1 | — | **100.0%** | `██████████` | RFC 3492 IDNA punycode encode/decode |
| `node:querystring` | 🟢 High | **100.0%** (7/7) | 4 / 0 / 4 | — | **100.0%** | `██████████` | Surrogate pair & maxKeys edge cases |
| `node:readline` | 🟢 High | **100.0%** (8/8) | 19 / 0 / 19 | 6 / 7 | **96.2%** | `██████████` | Interactive TTY editing, history, readline/promises |
| `node:repl` | 🟢 High | **100.0%** (6/6) | 5 / 0 / 5 | — | **100.0%** | `██████████` | Interactive REPL server, custom eval & autocomplete |
| `node:sqlite` | 🟢 High | **100.0%** (4/4) | — | — | — | — | Native SQLite3 live via bun:sqlite (32/32 smoke checks); node:sqlite DatabaseSync alias planned |
| `node:stream` | 🟢 High | **100.0%** (20/20) | 259 / 0 / 260 | 2 / 2 | **99.6%** | `██████████` | Full Readable/Writable/Duplex/Transform backpressure, pipeline & web interop |
| `node:stream/consumers` | 🟢 High | **100.0%** (5/5) | 259 / 0 / 260 | 2 / 2 | **99.6%** | `██████████` | Streaming backpressure & abort handling (shares `stream` suite) |
| `node:stream/promises` | 🟢 High | **100.0%** (2/2) | 259 / 0 / 260 | 2 / 2 | **99.6%** | `██████████` | Async pipeline() and finished() with AbortSignal (shares `stream` suite) |
| `node:stream/web` | 🟢 High | **100.0%** (17/17) | 259 / 0 / 260 | 2 / 2 | **99.6%** | `██████████` | Full WHATWG ByteLength/CountQueuingStrategy, BYOB readers, pipeThrough (shares `stream` suite) |
| `node:string_decoder` | 🟡 Partial | **100.0%** (1/1) | 3 / 0 / 3 | 0 / 1 | **75.0%** | `████████░░` | All multi-byte UTF-8/UTF-16/base64 chunk boundary edge cases |
| `node:test` | 🟡 Partial | — | 7 / 0 / 7 | 0 / 1 | **87.5%** | `█████████░` | Subtests, reporters, coverage, concurrency, mock timers |
| `node:timers` | 🟢 High | **100.0%** (10/10) | 54 / 2 / 56 | 1 / 1 | **100.0%** | `██████████` | Full ref/unref/refresh/hasRef handle semantics |
| `node:timers/promises` | 🟢 High | **100.0%** (4/4) | 54 / 2 / 56 | 1 / 1 | **100.0%** | `██████████` | setInterval async iterator & AbortSignal cancellation |
| `node:tls` | 🟢 High | **100.0%** (18/18) | 136 / 13 / 151 | 15 / 22 | **96.2%** | `██████████` | Native TLS sockets, ALPN, SNI, mutual TLS, custom CA bundles |
| `node:trace_events` | 🔴 Planned | **100.0%** (2/2) | — | — | — | — | V8/runtime trace category recording |
| `node:tty` | 🟢 High | **100.0%** (3/3) | 3 / 0 / 3 | — | **100.0%** | `██████████` | ReadStream raw mode, WriteStream resize events |
| `node:url` | 🟢 High | **100.0%** (13/13) | 37 / 0 / 38 | 9 / 17 | **92.0%** | `█████████░` | Full WHATWG URL / URLPattern / legacy url edge cases |
| `node:util` | 🟡 Partial | **100.0%** (45/45) | 16 / 4 / 22 | 13 / 17 | **82.9%** | `████████░░` | util.inspect formatting parity, MIMEType, parseEnv, full util.types |
| `node:v8` | 🟡 Partial | **100.0%** (22/22) | 5 / 0 / 5 | 1 / 2 | **85.7%** | `█████████░` | Serializer/Deserializer, heap snapshot/statistics, startup snapshot |
| `node:vm` | 🟢 High | **100.0%** (10/10) | 94 / 0 / 97 | 2 / 7 | **92.3%** | `█████████░` | Isolated realms/contexts, SourceTextModule, timeout interrupts |
| `node:wasi` | 🔴 Planned | **100.0%** (1/1) | — | — | — | — | WASI preview1 syscall host bindings |
| `node:worker_threads` | 🟢 High | **100.0%** (19/19) | 54 / 0 / 55 | 4 / 5 | **96.7%** | `██████████` | Real OS-thread JS isolates, MessageChannel transferables, SharedArrayBuffer |
| `node:zlib` | 🟢 High | **100.0%** (47/47) | 56 / 0 / 57 | 7 / 9 | **95.5%** | `██████████` | Streaming Deflate/Inflate/Gzip/Gunzip/Brotli/Zstd classes & options |

## Top Remaining Node.js Failure Blockers

| Count | Top Error |
|---:|---|
| 12 | `at NodeAssertionError (<anonymous>:<line>)` |
| 7 | `TIMEOUT (6.0s)` |
| 2 | `AssertionError: Expected values to be strictly deep-equal:` |
| 1 | `'RangeError: Invalid string length'` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-common-gc.js (0 pass, 0 skip, 0 todo)` |
| 1 | `Uncaught uncaughtException: Error: FIPS mode not supported` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-http-server-connections-checking-leak.js (0` |
| 1 | `Uncaught uncaughtException: Error: Cannot find module '../common/websocket-server'` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-https-server-connections-checking-leak.js (` |
| 1 | `PASS /root/home-compat/packages/runtime/test/test/js/node/test/parallel/test-stream2-writable.js (0 pass, 0 skip, 0 todo` |
| 1 | `-   stack: 'Error: Sample Error\n    at <anonymous> (file:///:<line>)'` |
| 1 | `'/root/home-compat/packages/runtime/test/test/js/node/test/fixtures/keys/rsa_cert.crt:2: Expression expected. (TS1109)\n` |

## Updating Locally

```bash
python3 scripts/run-upstream-compat-suite.py \
  --suites node_parallel,node_sequential,bun_node \
  --workers 2 --md-out docs/docs/COMPATIBILITY_STATUS.md \
  --node-md-out docs/docs/PARITY-NODE.md
```
