# Home Compatibility Status — TypeScript, Bun, and Node.js

_Generated on 2026-12-07 02:43 UTC against commit `686f9dd02` using the real upstream TypeScript, Bun, Web, and Node.js test suites vendored in this repository._

Pass rates are computed honestly over **runnable** tests (`passed / (total - skipped)`); platform/feature skips (`1..0 # Skipped:`) are reported separately and excluded from pass counts.

## Executive Summary

| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---|---:|---:|---:|---:|---:|
| **TypeScript CLI & Checker Parity Suites (vs TS 7.0.2 & 5.9.3)** | `scripts/tests/test-ts-*.py` | 30 | 0 | 0 | 30 | **100.0%** |
| **Official TypeScript Conformance Suite (coarse)** | `_submodules/typescript-go/_submodules/TypeScript/tests/cases/conformance/**` | 3778 | 354 | 64 | 4196 | **98.3%** |
| **Bun Official Test Suite (js/bun)** | `packages/runtime/test/test/js/bun/**` | 73 | 0 | 355 | 428 | **17.1%** |
| **Web API Test Suite (js/web)** | `packages/runtime/test/test/js/web/**` | 14 | 0 | 137 | 151 | **9.3%** |
| **Bun Node.js Compat Suite (js/node)** | `packages/runtime/test/test/js/node/**/*.test.*` | 39 | 0 | 226 | 265 | **14.7%** |
| **Official Node.js Test Suite (test/parallel)** | `packages/runtime/test/test/js/node/test/parallel/test-*` | 400 | 690 | 1728 | 2818 | **18.8%** |
| **Official Node.js Test Suite (test/sequential)** | `packages/runtime/test/test/js/node/test/sequential/test-*` | 7 | 16 | 27 | 50 | **20.6%** |

## Official TypeScript Conformance Suite (coarse) (`3778/3842` runnable passed, `354` skipped, 98.3%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `(other)` | 1164 | 0 | 21 | 1185 | 98.2% |
| `es6` | 669 | 0 | 5 | 674 | 99.3% |
| `parser` | 626 | 0 | 2 | 628 | 99.7% |
| `types` | 599 | 0 | 14 | 613 | 97.7% |
| `expressions` | 335 | 0 | 5 | 340 | 98.5% |
| `classes` | 287 | 0 | 3 | 290 | 99.0% |
| `async` | 118 | 0 | 0 | 118 | 100.0% |
| `internalModules` | 57 | 0 | 2 | 59 | 96.6% |
| `interfaces` | 56 | 0 | 0 | 56 | 100.0% |
| `override` | 24 | 0 | 0 | 24 | 100.0% |
| `es7` | 23 | 0 | 0 | 23 | 100.0% |
| `salsa` | 18 | 0 | 2 | 20 | 90.0% |
| `statements` | 17 | 0 | 0 | 17 | 100.0% |
| `jsdoc` | 13 | 0 | 2 | 15 | 86.7% |
| `functions` | 13 | 0 | 0 | 13 | 100.0% |
| `generators` | 13 | 0 | 0 | 13 | 100.0% |
| `enums` | 12 | 0 | 1 | 13 | 92.3% |
| `references` | 12 | 0 | 1 | 13 | 92.3% |
| `constEnums` | 9 | 0 | 0 | 9 | 100.0% |
| `emitter` | 9 | 0 | 0 | 9 | 100.0% |
| `jsx` | 8 | 0 | 1 | 9 | 88.9% |
| `ambient` | 8 | 0 | 0 | 8 | 100.0% |
| `externalModules` | 6 | 0 | 2 | 8 | 75.0% |
| `importDefer` | 4 | 0 | 1 | 5 | 80.0% |
| `decorators` | 4 | 0 | 0 | 4 | 100.0% |
| `es2024` | 3 | 0 | 0 | 3 | 100.0% |
| `asyncGenerators` | 2 | 0 | 0 | 2 | 100.0% |
| `additionalChecks` | 1 | 0 | 0 | 1 | 100.0% |
| `es2023` | 1 | 0 | 0 | 1 | 100.0% |
| `esDecorators` | 1 | 0 | 0 | 1 | 100.0% |
| `esnext` | 1 | 0 | 0 | 1 | 100.0% |
| `declarationEmit` | 0 | 0 | 1 | 1 | 0.0% |
| `directives` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Official TypeScript Conformance Suite (coarse))

| Count | Error |
|---:|---|
| 38 | `@@ diagnostic mismatch` |
| 19 | `TIMEOUT (45.0s)` |
| 7 | `expected at least one diagnostic; got none` |

## Bun Official Test Suite (js/bun) (`73/428` runnable passed, `0` skipped, 17.1%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `test` | 19 | 0 | 56 | 75 | 25.3% |
| `util` | 12 | 0 | 44 | 56 | 21.4% |
| `spawn` | 7 | 0 | 33 | 40 | 17.5% |
| `resolve` | 6 | 0 | 30 | 36 | 16.7% |
| `shell` | 5 | 0 | 33 | 38 | 13.2% |
| `(root)` | 4 | 0 | 5 | 9 | 44.4% |
| `http` | 3 | 0 | 45 | 48 | 6.2% |
| `jsc` | 3 | 0 | 3 | 6 | 50.0% |
| `glob` | 2 | 0 | 4 | 6 | 33.3% |
| `md` | 2 | 0 | 4 | 6 | 33.3% |
| `css` | 1 | 0 | 15 | 16 | 6.2% |
| `s3` | 1 | 0 | 10 | 11 | 9.1% |
| `cookie` | 1 | 0 | 4 | 5 | 20.0% |
| `ffi` | 1 | 0 | 4 | 5 | 20.0% |
| `net` | 1 | 0 | 4 | 5 | 20.0% |
| `sqlite` | 1 | 0 | 2 | 3 | 33.3% |
| `yaml` | 1 | 0 | 2 | 3 | 33.3% |
| `binary` | 1 | 0 | 0 | 1 | 100.0% |
| `compile` | 1 | 0 | 0 | 1 | 100.0% |
| `fetch` | 1 | 0 | 0 | 1 | 100.0% |
| `transpiler` | 0 | 0 | 5 | 5 | 0.0% |
| `image` | 0 | 0 | 4 | 4 | 0.0% |
| `websocket` | 0 | 0 | 4 | 4 | 0.0% |
| `console` | 0 | 0 | 3 | 3 | 0.0% |
| `cron` | 0 | 0 | 3 | 3 | 0.0% |
| `crypto` | 0 | 0 | 3 | 3 | 0.0% |
| `io` | 0 | 0 | 3 | 3 | 0.0% |
| `terminal` | 0 | 0 | 3 | 3 | 0.0% |
| `udp` | 0 | 0 | 3 | 3 | 0.0% |
| `webview` | 0 | 0 | 3 | 3 | 0.0% |
| `dns` | 0 | 0 | 2 | 2 | 0.0% |
| `jsc-stress` | 0 | 0 | 2 | 2 | 0.0% |
| `json5` | 0 | 0 | 2 | 2 | 0.0% |
| `plugin` | 0 | 0 | 2 | 2 | 0.0% |
| `sourcemap` | 0 | 0 | 2 | 2 | 0.0% |
| `bundler` | 0 | 0 | 1 | 1 | 0.0% |
| `import-attributes` | 0 | 0 | 1 | 1 | 0.0% |
| `ini` | 0 | 0 | 1 | 1 | 0.0% |
| `jsonc` | 0 | 0 | 1 | 1 | 0.0% |
| `jsonl` | 0 | 0 | 1 | 1 | 0.0% |
| `patch` | 0 | 0 | 1 | 1 | 0.0% |
| `perf` | 0 | 0 | 1 | 1 | 0.0% |
| `perf_hooks` | 0 | 0 | 1 | 1 | 0.0% |
| `repl` | 0 | 0 | 1 | 1 | 0.0% |
| `stream` | 0 | 0 | 1 | 1 | 0.0% |
| `sys` | 0 | 0 | 1 | 1 | 0.0% |
| `typescript` | 0 | 0 | 1 | 1 | 0.0% |
| `wasm` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Bun Official Test Suite (js/bun))

| Count | Error |
|---:|---|
| 54 | `TIMEOUT (5.0s)` |
| 8 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 7 | `Error: Expected 1 to be 0` |
| 6 | `home-tool (zig-js): TypeError: Cannot destructure property 'minifyTest' from null or undefined value` |
| 6 | `home-tool (zig-js): Error: cannot emit module <path>` |
| 5 | `Error: Expected function to throw` |
| 5 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 5 | `Error: Inline snapshot mismatch:` |
| 3 | `Error: Command <path> failed:` |
| 3 | `home-tool (zig-js): TypeError: Cannot destructure property 'parse' from null or undefined value` |
| 3 | `home-tool (zig-js): Error: cannot resolve module react-dom/server from <path>` |
| 2 | `home-tool (zig-js): TypeError: Bun.serve requires a fetch(request) handler` |

## Web API Test Suite (js/web) (`14/151` runnable passed, `0` skipped, 9.3%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `fetch` | 7 | 0 | 54 | 61 | 11.5% |
| `websocket` | 3 | 0 | 20 | 23 | 13.0% |
| `timers` | 1 | 0 | 7 | 8 | 12.5% |
| `(root)` | 1 | 0 | 5 | 6 | 16.7% |
| `console` | 1 | 0 | 3 | 4 | 25.0% |
| `url` | 1 | 0 | 1 | 2 | 50.0% |
| `workers` | 0 | 0 | 12 | 12 | 0.0% |
| `encoding` | 0 | 0 | 8 | 8 | 0.0% |
| `streams` | 0 | 0 | 7 | 7 | 0.0% |
| `html` | 0 | 0 | 5 | 5 | 0.0% |
| `request` | 0 | 0 | 4 | 4 | 0.0% |
| `abort` | 0 | 0 | 3 | 3 | 0.0% |
| `broadcastchannel` | 0 | 0 | 3 | 3 | 0.0% |
| `crypto` | 0 | 0 | 2 | 2 | 0.0% |
| `intl` | 0 | 0 | 1 | 1 | 0.0% |
| `urlpattern` | 0 | 0 | 1 | 1 | 0.0% |
| `util` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Web API Test Suite (js/web))

| Count | Error |
|---:|---|
| 39 | `TIMEOUT (5.0s)` |
| 4 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 3 | `RangeError: The encoding label provided is invalid.` |
| 3 | `SyntaxError: JSON Parse error: Unexpected EOF` |
| 2 | `Error: Expected 1 to be 0` |
| 2 | `home-tool (zig-js): Error: cannot resolve module node:tls from <path>` |
| 2 | `TypeError: ReadableStream Request body requires duplex` |
| 2 | `Uncaught uncaughtException: TypeError: timer.refresh is not a function. (In 'timer.refresh()', 'timer.refresh' is undefi` |
| 2 | `home-tool (zig-js): Error: cannot resolve module ws from <path>` |
| 2 | `TypeError: Bun.listen is not a function. (In 'Bun.listen({ socket: { data(socket, data) {` |
| 1 | `Error: Expected "home-tool (zig-js): SyntaxError: Unexpected identifier 'delivered'" to be ""` |
| 1 | `Error: Expected { stdout: "", exitCode: 1, stderr: "home-tool (zig-js): TypeError: Bun.gc is not a function. (In 'Bun.gc` |

## Bun Node.js Compat Suite (js/node) (`39/265` runnable passed, `0` skipped, 14.7%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `url` | 9 | 0 | 8 | 17 | 52.9% |
| `path` | 8 | 0 | 11 | 19 | 42.1% |
| `(root)` | 5 | 0 | 16 | 21 | 23.8% |
| `fs` | 4 | 0 | 17 | 21 | 19.0% |
| `process` | 3 | 0 | 14 | 17 | 17.6% |
| `http` | 2 | 0 | 20 | 22 | 9.1% |
| `tls` | 2 | 0 | 20 | 22 | 9.1% |
| `crypto` | 1 | 0 | 16 | 17 | 5.9% |
| `module` | 1 | 0 | 7 | 8 | 12.5% |
| `net` | 1 | 0 | 6 | 7 | 14.3% |
| `assert` | 1 | 0 | 4 | 5 | 20.0% |
| `async_hooks` | 1 | 0 | 4 | 5 | 20.0% |
| `console` | 1 | 0 | 1 | 2 | 50.0% |
| `util` | 0 | 0 | 17 | 17 | 0.0% |
| `zlib` | 0 | 0 | 9 | 9 | 0.0% |
| `child_process` | 0 | 0 | 8 | 8 | 0.0% |
| `readline` | 0 | 0 | 7 | 7 | 0.0% |
| `vm` | 0 | 0 | 7 | 7 | 0.0% |
| `http2` | 0 | 0 | 5 | 5 | 0.0% |
| `watch` | 0 | 0 | 5 | 5 | 0.0% |
| `worker_threads` | 0 | 0 | 5 | 5 | 0.0% |
| `dns` | 0 | 0 | 3 | 3 | 0.0% |
| `inspector` | 0 | 0 | 2 | 2 | 0.0% |
| `stream` | 0 | 0 | 2 | 2 | 0.0% |
| `v8` | 0 | 0 | 2 | 2 | 0.0% |
| `dgram` | 0 | 0 | 1 | 1 | 0.0% |
| `diagnostics_channel` | 0 | 0 | 1 | 1 | 0.0% |
| `events` | 0 | 0 | 1 | 1 | 0.0% |
| `os` | 0 | 0 | 1 | 1 | 0.0% |
| `perf_hooks` | 0 | 0 | 1 | 1 | 0.0% |
| `promise` | 0 | 0 | 1 | 1 | 0.0% |
| `string_decoder` | 0 | 0 | 1 | 1 | 0.0% |
| `test_runner` | 0 | 0 | 1 | 1 | 0.0% |
| `timers` | 0 | 0 | 1 | 1 | 0.0% |
| `timers.promises` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Bun Node.js Compat Suite (js/node))

| Count | Error |
|---:|---|
| 18 | `TIMEOUT (5.0s)` |
| 14 | `at AssertionError (home:tool-builtins-install:<line>)` |
| 9 | `home-tool (zig-js): Error: cannot resolve module tls from <path>` |
| 9 | `home-tool (zig-js): Error: cannot resolve module node:tls from <path>` |
| 7 | `home-tool (zig-js): Error: Test runner did not settle before exit` |
| 4 | `Error: Expected function to throw` |
| 4 | `Error: Expected 1 to be 0` |
| 4 | `home-tool (zig-js): Error: cannot resolve module node:http2 from <path>` |
| 3 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 3 | `Error: Expected 2 to be 0` |
| 2 | `Error: Expected thrown error (The "string" argument must be of type string) to match "The \"string\" argument must be of` |
| 2 | `home-tool (zig-js): Error: cannot resolve module node:inspector from <path>` |

## Official Node.js Test Suite (test/parallel) (`400/2128` runnable passed, `690` skipped, 18.8%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `http` | 57 | 9 | 291 | 357 | 16.4% |
| `fs` | 53 | 8 | 267 | 328 | 16.6% |
| `stream` | 42 | 2 | 216 | 260 | 16.3% |
| `timers` | 29 | 2 | 25 | 56 | 53.7% |
| `process` | 23 | 1 | 60 | 84 | 27.7% |
| `vm` | 20 | 0 | 77 | 97 | 20.6% |
| `events` | 20 | 0 | 19 | 39 | 51.3% |
| `crypto` | 19 | 88 | 0 | 107 | 100.0% |
| `module` | 14 | 2 | 29 | 45 | 32.6% |
| `buffer` | 11 | 7 | 46 | 64 | 19.3% |
| `child_process` | 8 | 4 | 77 | 89 | 9.4% |
| `diagnostics_channel` | 8 | 18 | 9 | 35 | 47.1% |
| `url` | 6 | 0 | 32 | 38 | 15.8% |
| `path` | 6 | 0 | 10 | 16 | 37.5% |
| `async_hooks` | 5 | 0 | 13 | 18 | 27.8% |
| `net` | 4 | 4 | 135 | 143 | 2.9% |
| `util` | 4 | 3 | 15 | 22 | 21.1% |
| `console` | 4 | 0 | 10 | 14 | 28.6% |
| `promise` | 4 | 0 | 6 | 10 | 40.0% |
| `whatwg` | 4 | 0 | 6 | 10 | 40.0% |
| `runner` | 4 | 0 | 3 | 7 | 57.1% |
| `dns` | 3 | 0 | 20 | 23 | 13.0% |
| `assert` | 3 | 0 | 12 | 15 | 20.0% |
| `v8` | 3 | 0 | 2 | 5 | 60.0% |
| `microtask` | 3 | 0 | 0 | 3 | 100.0% |
| `encoding` | 2 | 0 | 6 | 8 | 25.0% |
| `global` | 2 | 1 | 1 | 4 | 66.7% |
| `querystring` | 2 | 0 | 2 | 4 | 50.0% |
| `signal` | 2 | 0 | 2 | 4 | 50.0% |
| `eval` | 2 | 0 | 0 | 2 | 100.0% |
| `listen` | 2 | 0 | 0 | 2 | 100.0% |
| `tls` | 1 | 149 | 1 | 151 | 50.0% |
| `zlib` | 1 | 1 | 55 | 57 | 1.8% |
| `file` | 1 | 0 | 6 | 7 | 14.3% |
| `pipe` | 1 | 1 | 5 | 7 | 16.7% |
| `os` | 1 | 0 | 4 | 5 | 20.0% |
| `shadow` | 1 | 0 | 4 | 5 | 20.0% |
| `stdio` | 1 | 0 | 3 | 4 | 25.0% |
| `inspector` | 1 | 1 | 1 | 3 | 50.0% |
| `blocklist` | 1 | 0 | 1 | 2 | 50.0% |
| `exception` | 1 | 0 | 1 | 2 | 50.0% |
| `intl` | 1 | 0 | 1 | 2 | 50.0% |
| `memory` | 1 | 0 | 1 | 2 | 50.0% |
| `no` | 1 | 0 | 1 | 2 | 50.0% |
| `abortsignal` | 1 | 0 | 0 | 1 | 100.0% |
| `arm` | 1 | 0 | 0 | 1 | 100.0% |
| `atomics` | 1 | 0 | 0 | 1 | 100.0% |
| `bad` | 1 | 0 | 0 | 1 | 100.0% |
| `beforeexit` | 1 | 0 | 0 | 1 | 100.0% |
| `client` | 1 | 0 | 0 | 1 | 100.0% |
| `eventsource` | 1 | 0 | 0 | 1 | 100.0% |
| `finalization` | 1 | 0 | 0 | 1 | 100.0% |
| `handle` | 1 | 0 | 0 | 1 | 100.0% |
| `instanceof` | 1 | 0 | 0 | 1 | 100.0% |
| `kill` | 1 | 0 | 0 | 1 | 100.0% |
| `math` | 1 | 0 | 0 | 1 | 100.0% |
| `messagechannel` | 1 | 0 | 0 | 1 | 100.0% |
| `permission` | 1 | 0 | 0 | 1 | 100.0% |
| `regression` | 1 | 0 | 0 | 1 | 100.0% |
| `sigint` | 1 | 0 | 0 | 1 | 100.0% |
| `sync` | 1 | 0 | 0 | 1 | 100.0% |
| `utf8` | 1 | 0 | 0 | 1 | 100.0% |
| `http2` | 0 | 269 | 3 | 272 | 0.0% |
| `dgram` | 0 | 3 | 63 | 66 | 0.0% |
| `https` | 0 | 62 | 0 | 62 | 0.0% |
| `worker_threads` | 0 | 2 | 53 | 55 | 0.0% |
| `cluster` | 0 | 2 | 52 | 54 | 0.0% |
| `eslint` | 0 | 24 | 0 | 24 | 0.0% |
| `readline` | 0 | 5 | 14 | 19 | 0.0% |
| `debugger` | 0 | 7 | 0 | 7 | 0.0% |
| `repl` | 0 | 0 | 5 | 5 | 0.0% |
| `common` | 0 | 0 | 4 | 4 | 0.0% |
| `domain` | 0 | 1 | 3 | 4 | 0.0% |
| `promises` | 0 | 0 | 4 | 4 | 0.0% |
| `quic` | 0 | 4 | 0 | 4 | 0.0% |
| `icu` | 0 | 1 | 2 | 3 | 0.0% |
| `socket` | 0 | 0 | 3 | 3 | 0.0% |
| `string_decoder` | 0 | 0 | 3 | 3 | 0.0% |
| `tty` | 0 | 0 | 3 | 3 | 0.0% |
| `cli` | 0 | 0 | 2 | 2 | 0.0% |
| `errors` | 0 | 0 | 2 | 2 | 0.0% |
| `internal` | 0 | 1 | 1 | 2 | 0.0% |
| `mime` | 0 | 0 | 2 | 2 | 0.0% |
| `outgoing` | 0 | 0 | 2 | 2 | 0.0% |
| `preload` | 0 | 0 | 2 | 2 | 0.0% |
| `set` | 0 | 1 | 1 | 2 | 0.0% |
| `windows` | 0 | 2 | 0 | 2 | 0.0% |
| `binding` | 0 | 0 | 1 | 1 | 0.0% |
| `blob` | 0 | 1 | 0 | 1 | 0.0% |
| `broadcastchannel` | 0 | 0 | 1 | 1 | 0.0% |
| `c` | 0 | 0 | 1 | 1 | 0.0% |
| `config` | 0 | 1 | 0 | 1 | 0.0% |
| `coverage` | 0 | 0 | 1 | 1 | 0.0% |
| `datetime` | 0 | 0 | 1 | 1 | 0.0% |
| `debug` | 0 | 1 | 0 | 1 | 0.0% |
| `delayed` | 0 | 0 | 1 | 1 | 0.0% |
| `destroy` | 0 | 0 | 1 | 1 | 0.0% |
| `domexception` | 0 | 0 | 1 | 1 | 0.0% |
| `dsa` | 0 | 1 | 0 | 1 | 0.0% |
| `emit` | 0 | 0 | 1 | 1 | 0.0% |
| `fetch` | 0 | 0 | 1 | 1 | 0.0% |
| `filehandle` | 0 | 0 | 1 | 1 | 0.0% |
| `messageevent` | 0 | 0 | 1 | 1 | 0.0% |
| `parse` | 0 | 0 | 1 | 1 | 0.0% |
| `perf` | 0 | 0 | 1 | 1 | 0.0% |
| `perf_hooks` | 0 | 0 | 1 | 1 | 0.0% |
| `performanceobserver` | 0 | 0 | 1 | 1 | 0.0% |
| `primitive` | 0 | 0 | 1 | 1 | 0.0% |
| `punycode` | 0 | 0 | 1 | 1 | 0.0% |
| `queue` | 0 | 0 | 1 | 1 | 0.0% |
| `ref` | 0 | 0 | 1 | 1 | 0.0% |
| `resource` | 0 | 0 | 1 | 1 | 0.0% |
| `socketaddress` | 0 | 0 | 1 | 1 | 0.0% |
| `streams` | 0 | 0 | 1 | 1 | 0.0% |
| `stringbytes` | 0 | 0 | 1 | 1 | 0.0% |
| `sys` | 0 | 0 | 1 | 1 | 0.0% |
| `tz` | 0 | 1 | 0 | 1 | 0.0% |
| `warn` | 0 | 0 | 1 | 1 | 0.0% |
| `weakref` | 0 | 0 | 1 | 1 | 0.0% |
| `websocket` | 0 | 0 | 1 | 1 | 0.0% |
| `webstream` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Official Node.js Test Suite (test/parallel))

| Count | Error |
|---:|---|
| 146 | `TIMEOUT (5.0s)` |
| 127 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 98 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Assertion failed (strictEqual)` |
| 75 | `home-tool (zig-js): Error: cannot resolve module dgram from <path>` |
| 61 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Missing expected exception` |
| 57 | `home-tool (zig-js): Error: cannot resolve module cluster from <path>` |
| 43 | `home-tool (zig-js): Error: cannot resolve module stream/iter from <path>` |
| 38 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (strictEqual)` |
| 33 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: Assertion failed (strictEqual)` |
| 29 | `home-tool (zig-js): TypeError: net.createServer is not a function. (In 'net.createServer()', 'net.createServer' is undef` |
| 22 | `home-tool (zig-js): Error: Module evaluation is still pending: <path>` |
| 14 | `home-tool (zig-js): TypeError: undefined is not a constructor (evaluating 'new Worker('` |

## Official Node.js Test Suite (test/sequential) (`7/34` runnable passed, `16` skipped, 20.6%)

| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |
|---|---:|---:|---:|---:|---:|
| `http` | 2 | 0 | 2 | 4 | 50.0% |
| `timers` | 2 | 0 | 0 | 2 | 100.0% |
| `net` | 1 | 0 | 9 | 10 | 10.0% |
| `fs` | 1 | 0 | 3 | 4 | 25.0% |
| `child_process` | 1 | 0 | 2 | 3 | 33.3% |
| `sea` | 0 | 9 | 0 | 9 | 0.0% |
| `tls` | 0 | 4 | 0 | 4 | 0.0% |
| `vm` | 0 | 0 | 3 | 3 | 0.0% |
| `dgram` | 0 | 0 | 2 | 2 | 0.0% |
| `stream` | 0 | 0 | 2 | 2 | 0.0% |
| `buffer` | 0 | 0 | 1 | 1 | 0.0% |
| `crypto` | 0 | 1 | 0 | 1 | 0.0% |
| `debug` | 0 | 1 | 0 | 1 | 0.0% |
| `http2` | 0 | 1 | 0 | 1 | 0.0% |
| `init` | 0 | 0 | 1 | 1 | 0.0% |
| `module` | 0 | 0 | 1 | 1 | 0.0% |
| `perf_hooks` | 0 | 0 | 1 | 1 | 0.0% |

### Top Failure Reasons (Official Node.js Test Suite (test/sequential))

| Count | Error |
|---:|---|
| 3 | `home-tool (zig-js): TypeError: net.createConnection is not a function. (In 'net.createConnection(common.PORT)', 'net.cre` |
| 2 | `home-tool (zig-js): Error: cannot resolve module dgram from <path>` |
| 2 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Assertion failed (strictEqual)` |
| 2 | `Uncaught uncaughtException: AssertionError [ERR_ASSERTION]: Assertion failed (strictEqual)` |
| 2 | `home-tool (zig-js): TypeError: net.createServer is not a function. (In 'net.createServer()', 'net.createServer' is undef` |
| 1 | `home-tool (zig-js): RangeError: Invalid ArrayBuffer length` |
| 1 | `home-tool (zig-js): AssertionError [ERR_ASSERTION]: Thrown error did not match expected specification` |
| 1 | `home-tool (zig-js): TypeError: fs.watch is not a function. (In 'fs.watch(filepath)', 'fs.watch' is undefined)` |
| 1 | `Uncaught unhandledRejection: AssertionError [ERR_ASSERTION]: The input did not match /ECONNREFUSED/` |
| 1 | `home-tool (zig-js): Error: Home readdir recursive enumeration is not implemented` |
| 1 | `SERVER 2>home-tool (zig-js): Error: cannot resolve module worker_threads from <path>` |
| 1 | `Uncaught uncaughtException: Error: Command failed: /bin/sh -c "${ESCAPED_0}" "${ESCAPED_1}"` |
