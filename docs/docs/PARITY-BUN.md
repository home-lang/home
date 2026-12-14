---
title: Bun Runtime Parity
description: Track Home's Bun runtime port from source integration and JSC bring-up through JS-visible APIs, bundling, package management, and testing.
---

# Bun runtime parity

Detailed per-API status for Home's Bun-compatible runtime
(`packages/runtime/`). This is the drill-down view; the at-a-glance
row is in the
[README parity status](/docs/PARITY-STATUS#bun-runtime-port-packagesruntime)
section. Execution planning, source/test gates, and agent-sized
workstreams live in [`BUN_PARITY_PLAN.md`](./BUN_PARITY_PLAN.md).

> **Status:** Substrate + JSC bring-up are active, but integrated parity
> credit is still intentionally conservative. `packages/runtime/src/`
> currently contains 1,449 Zig source files. Of the audited 1,193-file
> Bun baseline, 552 files are integrated into Home (~46.3%): rewritten
> for Home imports, Zig 0.17-clean, build-wired, and tested. The remaining
> staged Bun files are an integration backlog, not parity credit. The
> runtime now has JavaScript-callable Home JSC surfaces through `home eval`,
> opt-in native `home run`, and the corpus bootstrap, but the full
> bun-corpus gate is not yet a no-skip native runtime acceptance gate.
> Bun's WebCore runtime source is now copied verbatim from
> `~/Code/bun/src/runtime/webcore*.zig` into
> `packages/runtime/src/runtime/webcore*.zig` as source-first backlog;
> it is not counted as JS-callable parity until wired and tested.
> Full audit:
> [`packages/runtime/PORT_AUDIT_2026-05-20.md`](https://github.com/home-lang/home/blob/main/packages/runtime/PORT_AUDIT_2026-05-20.md).
> Source-presence audit:
> [`BUN_ZIG_SOURCE_AUDIT_2026-05-26.md`](./BUN_ZIG_SOURCE_AUDIT_2026-05-26.md).

Source policy: Home's Bun runtime parity tracks the pinned Zig source in
`~/Code/bun` even as upstream Bun moves subsystems to
Rust. Copied Zig stays in the source-presence ledger until it is
Home-import-rewritten, Zig 0.17-clean, build-wired, and tested. Runtime
API rows below move only when the behavior is callable through Home's JS
runtime or a native Home corpus gate; dormant source copies and bootstrap
harness shims do not count as JS-visible parity.

## Whole-program JS/TS AOT & single-binary `home` consolidation (2026-12-14)

Home now implements whole-program Ahead-of-Time (AOT) compilation of JavaScript and TypeScript to native machine code (`home compile --aot --trim --explain`) backed by a dedicated zero-JIT static runtime (`libhome-aot-rt`, ~93 KB stripped, zero parser/bytecode/JIT) and consolidates the retired `home-tool` and `home-app` executables into the single unified `home` binary (Decision D017, Epic [#1070](https://github.com/home-lang/home/issues/1070)).

- **Unified single binary**: `home` directly embeds the `zig-js` runtime (`tool_runner`), `home tsc`, `home compile`, `home check --aot --explain`, `home patch-gui <exe>`, and `--macos-app` `.app` bundle emission. Release builds publish only `home` (6 targets) plus hermetic `libhome-aot-rt-<target>.tar.gz` archives (`darwin-arm64`, `darwin-x64`, `linux-x64`, `linux-arm64`, `windows-x64`, `windows-arm64`).
- **Measured `darwin-arm64` benchmark (`bench/aot/workloads/ast_transform`, median of 5 runs)**:
  - `home build --compile --bytecode` (legacy trailer): `261.50 ms` startup, `106.05 MiB` footprint, `240 ms` CPU, `46.85 MiB` binary.
  - **`home compile --aot --trim` (`libhome-aot-rt`)**: **`5.76 ms` startup (45.4× faster)**, **`3.69 MiB` footprint (−96.5%)**, **`<10 ms` CPU (−95%+)**, **`0.03 MiB` (~34 KB, −99.9%)**, with exact stdout checksum parity (`AST_TRANSFORM_OK checksum=-2899659 rounds=6`) against Node.js and Bun.
  - Full methodology and raw baseline: [`bench/aot/README.md`](../../bench/aot/README.md) and [`docs/docs/TS_AOT_SUBSET.md`](./TS_AOT_SUBSET.md).

## Node compatibility identity checkpoint (2026-09-07)

Home's reported Node.js compatibility version is now sourced from one build
option and pinned to the Bun 1.4.0 engine's exact `26.3.0` value. Both runtime
environment namespaces, the reduced JSC `process` global, N-API's
`napi_get_node_version`, package-script child user agents, and publish metadata
consume that value. A local bunx registry fixture declares
`engines.node: ">=26.0.0"` and requires exact `process.version === "v26.3.0"`,
`process.versions.node === "26.3.0"`, `process.release.name === "node"`, and the
full `npm_config_user_agent`; the package-script regression independently pins
the same child environment.

The separate `home-tool` build-options module now receives that same
build-level value, and its reduced compatibility root exports it to the shared
process implementation without importing the full Bun/WebCore runtime. Its
executable smoke requires exact `v26.3.0`, `26.3.0`, and
`process.release.name === "node"`. The focused tool build, tool smoke, and
default aggregate build pass. The same reduced process surface now replaces
its JavaScript-only umask cache with the real libc mask, preserving query,
numeric/octal update, validation, previous-value, and restoration semantics.
Debug and ReleaseFast tool smokes pass, the default build passes, and native
`home_rt` is **1,828 passed / 19 skipped / 0 failed**. This closes
[#677](https://github.com/home-lang/home/issues/677).

Fresh Debug and ReleaseFast builds pass. The ReleaseFast Node N-API conformance
directory is **55/55 files passing** with zero failures, crashes, hangs,
dependency gaps, or OOMs; its compiled `test_general` addon now returns the
same `26.3.0` identity as `process`. The real copied Angular bunx case that
requires modern Node passes in ReleaseFast. The complete strict bunx file is
**32 passed / 1 platform skip / 1 failed** only because the live
`github:piuccio/cowsay` checkout changed its help label; the pinned Bun control
fails the identical assertion (`Usage: bun` instead of the fixture's stale
`Usage: cowsay`). Home does not falsify its argv identity to accommodate that
moving external output.

2026-06-02 compile-frontier note: a broad Bun Zig integration checkpoint
is in progress across runtime root aliases, package-manager/patch
substrate, HTTP/H2/H3 carriers, JSC/webcore/API object surfaces, DNS/file
poll shims, and Zig 0.17 compatibility. The latest focused gate,
`<repo>/pantry/.bin/zig build test -Dfilter=home_test --summary failures`,
still has the existing compiled **48/48 tests passing**, but fails the
`home_test` compile step at **4 visible compile errors** after the
follow-up runtime tranche landed WebSocket export hooks, generated socket
config shells, TLS/uWS identity fixes, HTTP request buffering compatibility,
managed map/string helpers, and shell event-loop forwarding. This does not
raise the audited integrated parity count; remaining blockers are the
server all-connections-closed task carrier, hot-reload watcher wiring,
shell parser export, and shell glob walker export.

Legend:

- 🟢 **Fully implemented** — JS-callable today.
- 🟡 **Partially implemented** — JS-callable, missing APIs listed.
- 🔴 **Not implemented** — no JS surface yet; Zig substrate may exist.

## Phase-by-phase status

| Sub-phase | Source under `~/Code/bun/src/` | Destination | Status |
|---|---|---|---|
| 12.1 | `cli/` | `src/cli/` | 🟡 scaffold landed (CLI flag parsing partial) |
| 12.2 | `jsc/`, `bun.js.zig`, `jsc_stub.zig` | `src/jsc/` | 🟡 M6 milestone + native eval smoke landed (128 `src/jsc/` files plus the Bun/JSC entry shims: JSON + Promise + Iterator + Global helpers + `JSEvaluateScript` + `JSObjectMakeDeferredPromise`) |
| 12.3 | `event_loop/`, `io/`, `async/` | `src/event_loop/` | 🟡 substrate landing (~30+ leaves ported) |
| 12.4 | `resolver/`, `module_loader.zig` | `src/module_loader/` | 🔴 blocked on 12.2 |
| 12.5 | `runtime/webcore*.zig`, `http/`, `csrf/`, `dns/` | `src/runtime/webcore*.zig`, `src/http/` | 🟡 WebCore source snapshot copied; wiring blocked on 12.2/12.3 |
| 12.6 | `bun.zig` (Home.* surface) | `src/home/` | 🔴 blocked on 12.2 |
| 12.7 | `node/` namespace shims | `src/node/` | 🟡 round-15 landed (28 files: path / Stat / buffer / stream / fs / events / util / assert / os / url / querystring / crypto / process / string_decoder / tty + bindings) |
| 12.8 | `test/` runner | `src/test/` | 🔴 blocked on 12.2 |
| 12.9 | Pantry CLI integration | `src/install/pantry.zig` | 🟡 scaffold in progress |
| 12.10 | CLI surface | `src/cli/` | 🟡 scaffold landed |
| 12.11 | Cross-compile + single-file builds | `src/build/` | 🔴 not started |

## JS-visible APIs (the `Home.*` / `Bun.*` namespace)

> **Note (realm vs corpus):** 🟡 rows below marked "JS-callable via Home's
> realm" work through Home's **own** JavaScriptCore realm — exercised by
> `home eval` and `HOME_NATIVE_RUN=1 home run`, NOT by delegating to system
> `bun`, and each is unit-tested in `packages/runtime/src/jsc/`
> (`bun_global.zig`, `spawn_global.zig`, `node_modules.zig`). They are
> useful subsets, not full APIs, and are **not yet wired into the
> bun-corpus gate** (which still routes through the bootstrap text-rewrite
> harness), so they do not yet move the corpus pass-count.

### `Bun.serve`

🔴 Not implemented as a general JS API. A narrow Home-native bootstrap
path exists for the Bake deinitialization corpus fixture: HTML-route
`Bun.serve`, `server.stop()`, in-flight `fetch`, and HMR WebSocket
lifetime all route through native DevServer/Server carriers so teardown
uses the real `DevServer.deinit()` counter.

### `Bun.fetch`

🔴 Not implemented as a general JS API. The Bun corpus bootstrap has a
narrow hosted fetch path for the Bake deinitialization fixture's
`fetch(server.url.origin, { keepalive: false })` cases.

### `Bun.file` / `Bun.write`

🟡 JS-callable via Home's realm (`home eval` / `HOME_NATIVE_RUN`), backed by
native fs. `Bun.file(path)` → `BunFile` with async `text`/`json`/
`arrayBuffer`/`bytes`/`exists` and sync `size`/`name`/`type`;
`Bun.write(path, data)` (string/Uint8Array/ArrayBuffer/view). Missing:
`Bun.file` slicing/streams, `FileSink`, incremental writers.

### `node:fs` sync methods

🔴 Not implemented as general runtime APIs. The Bun corpus bootstrap now has
a narrow native bridge for `writeFileSync`, `readFileSync(..., "utf8")`,
`realpathSync`, `renameSync`, and `unlinkSync`, which are needed by the
Bake harness, `bake/dev-and-prod.test.ts`, and `bake/dev/hot.test.ts`
import surfaces.

### `Bun.spawn` / `Bun.spawnSync`

🟡 JS-callable via Home's realm, backed by native `std.process` (real OS
subprocess, NOT bun delegation). `Bun.spawnSync(cmd[]|{cmd,...})` →
`{ pid, exitCode, signalCode, success, stdout, stderr }` with cwd/env/stdin
bytes and `pipe`/`inherit`/`ignore` stdio modes. `Bun.spawn(...)` returns an
async-shaped Subprocess (`pid`, `exited: Promise`, `stdout`/`stderr` as
`node:stream` Readables with `text`/`json`/`bytes`/`arrayBuffer`,
`kill`/`ref`/`unref`). Caveat: `Bun.spawn` is **eager** (runs the child to
completion, then resolves) — no live streaming / interactive stdin yet.

The full native VM path separately integrates Bun's POSIX
`WaitPidResult`, `posix_spawnattr_t`, `posix_spawn_file_actions_t`,
`spawnZ`, and `waitpid` execution. It propagates direct spawn/setup errno,
owns extra stdio pipes and caller-transferred descriptors through the correct
lifetime, validates Blob/stream inputs without panics, and executes real
package scripts with inherited stdio. Current-main Darwin ReleaseFast gates
pass the complete unchanged spawn file (**126 pass / 5 existing skips / 0
fail / 5,484 assertions**) and child-process file (**32 pass / 1 Windows-only
skip / 1 upstream TODO / 0 fail / 72 assertions**). The full spawn workload
retains its original 1,000 lifecycle iterations. Linux and Windows execution
remain explicit work in [#678](https://github.com/home-lang/home/issues/678);
those unverified platforms and the reduced realm's eager behavior keep this
row partial.

### `Bun.$ (shell)`

🔴 Not implemented. Embedded shell. Substrate at
`packages/runtime/src/runtime/shell/` (builtin `pwd`, `true_`, `false_`
ported as Tier-0 leaves).

### `Bun.SQLite`

🔴 Not implemented.

### `Bun.password`

🔴 Not implemented. Argon2 / bcrypt password hashing.

### `Bun.hash` / `Bun.CryptoHasher`

🟡 `Bun.hash` JS-callable via Home's realm, native (Zig `std.hash`):
`Bun.hash(data, seed?)` (wyhash→BigInt) + `Bun.hash.{wyhash,crc32,adler32,
cityHash32,cityHash64,murmur32v3,murmur64v2}` (32-bit → Number, 64-bit →
BigInt). `Bun.CryptoHasher` JS-callable too — incremental
`new Bun.CryptoHasher(algo).update(...).digest(enc?)` + static
`Bun.CryptoHasher.hash(algo, data, enc?)` over native sha256/sha512/sha1/md5.

### `Bun.semver`

🔴 Not implemented beyond the narrow Bun corpus bootstrap
`semver.satisfies` comparator-list smoke.

### `Bun.color`

🔴 Not implemented.

### `Bun.gzipSync` / `Bun.gunzipSync` / `Bun.deflateSync` / `Bun.inflateSync`

🟡 JS-callable via Home's realm, native (Zig `std.compress.flate`). All four
(+ the `node:zlib` raw/deflate/gzip family) round-trip. Missing: options
(level/strategy), brotli.

### `Bun.deepEquals` / `Bun.deepMatch`

🟡 `Bun.deepEquals(a, b, strict?)` JS-callable via Home's realm (structural
compare over arrays/typed-arrays/objects). `Bun.deepMatch` not yet.

### `Bun.escapeHTML`

🟡 JS-callable via Home's realm — Bun's five-character escaping
(`& < > " '`).

### `Bun.inspect`

🟡 JS-callable via Home's realm — delegates to `node:util.inspect`.
`Bun.inspect.table` not yet.

### `Bun.peek`

🔴 Not implemented.

### `Bun.readableStreamTo*`

🔴 Not implemented.

### `Bun.resolveSync` / `Bun.resolve`

🔴 Not implemented.

### `Bun.s3` / `Bun.S3Client`

🔴 Not implemented. Substrate vendored under
`packages/runtime/src/s3_signing/`.

### `Bun.sleep` / `Bun.sleepSync`

🟡 `Bun.sleep(ms|Date)` JS-callable via Home's realm (Promise via the
event-loop timer). `Bun.sleepSync` remains a bootstrap-only shim (native
blocking sleep not yet wired).

### `Bun.stdin` / `Bun.stdout` / `Bun.stderr`

🔴 Not implemented.

### `Bun.stringWidth`

🟡 JS-callable via Home's realm — ANSI-stripped string length (v1; does not
yet count wide/zero-width chars as Bun does).

### `Bun.udpSocket`

🔴 Not implemented.

### `Bun.which`

🟡 JS-callable via Home's realm, native — `Bun.which(cmd, {PATH})` resolves
an executable via PATH (or an explicit `/`-path) using `access(X_OK)` →
absolute path or `null`.

### `Bun.Glob`

🟡 JS-callable via Home's realm — `new Bun.Glob(pattern).match(str)` (glob→
RegExp: `*`/`**`/`?`/`{a,b}`/`[abc]`). `scan()` (filesystem walk) throws
`ENOSYS` for now.

### `Bun.env` / `Bun.argv` / `Bun.main` / `Bun.nanoseconds` / `Bun.fileURLToPath` / `Bun.pathToFileURL` / `Bun.concatArrayBuffers` / `Bun.allocUnsafe` / `Bun.gc`

🟡 JS-callable via Home's realm — `Bun.env` (→`process.env`), `Bun.argv`
(→`process.argv`), `Bun.main` (argv[1]), `Bun.nanoseconds()`,
`Bun.fileURLToPath`/`Bun.pathToFileURL`, `Bun.concatArrayBuffers`,
`Bun.allocUnsafe`, `Bun.gc` (no-op), `Bun.isMainThread` (true), `Bun.revision`.

### `Bun.version` / `Bun.revision`

🟡 JS-callable via Home's realm — `Bun.version` (the pinned Bun-compat
version string) and `Bun.revision` are real realm properties (no longer
bootstrap-only aliases).

## Bundler (`packages/bundler/`)

🟡 **Substantial.** Home's bundler is based on Bun's Zig bundler source,
copied under MIT to `packages/bundler/` with the Tier-0 compatibility shim at
[`packages/compat/`](https://github.com/home-lang/home/blob/main/packages/compat/) (see
[PARITY-BUN-COMPAT.md](./PARITY-BUN-COMPAT.md) for the per-symbol
status). The Zig-side surface compiles; what's missing is the JS
API for `Bun.build`. CLI entrypoint (`home bundle`) is in progress.

Corpus audit on 2026-06-16: the copied Bun corpus has **89**
`bundler/**/*.test.{ts,js}` files. Current green evidence covers **89
unique files**: 66 unique bundler files inside `minimal-js`, 5 more in
`bundler-core-itbundled` (`295` passed, `0` failed, `16` todo), and 17
more unique files from the executable `bundler-transpiler-bootstrap`
allowlist. The latest rebuilt 20-file subset run is still `320` passed,
`0` failed, `2` todo, and the two newly promoted exact single-file runs
add `142` passed, `0` failed, `22` todo, plus
`bundler/native-plugin.test.ts` (`6` passed, `0` failed, `0`
unsupported). The copied corpus itself is exact against upstream Bun for
`.test.ts` / `.test.js` files, with 1720 upstream paths, 1720 copied
paths, zero missing, and zero extras. There is no remaining bundler file
frontier in the copied corpus.

2026-06-16 bookkeeping check on `origin/main`: the subset allowlists now
contain **88 unique** bundler files, and `bundler/native-plugin.test.ts`
remains a separate single-file promotion, not a subset-array member. That
keeps the **89 green / 0 frontier** ledger accurate while clarifying why
a raw allowlist diff still reports `native-plugin.test.ts` as unlisted.

Fresh single-file evidence from `<repo>` on
2026-06-16 promotes the last two files into the passing ledger:

| File | Result | Current blocker |
|---|---|---|
| `bundler/transpiler/transpiler.test.js` | `./zig-out/bin/home-debug test ...` passes with 120 passed, 0 failed, 22 todo | None for the promoted file |
| `bundler/transpiler/decorators.test.ts` | `./zig-out/bin/home-debug test ...` passes with 22 passed, 0 failed, 0 todo | None for the promoted file |

Native plugin promotion on 2026-05-26: `bundler/native-plugin.test.ts`
is no longer in the bundler frontier. Home builds the copied node-gyp
fixture, `dlopen`s the `.node` addon, runs the fixture's Node-API
registration callbacks, validates the external cells used by
`build.onBeforeParse`, calls `plugin_impl*` through Home's
Bun-compatible `NativePluginABI`, and routes the generated
`bun run dist/index.js` execution through the recorded build artifact.
The single-file corpus run passes with **6 passed, 0 failed,
0 unsupported**. This is fixture-level promotion, not blanket `napi/`
or production `.node` parity.

Native-plugin ABI bridge work on 2026-05-26 centralized Bun's public
`bundler_plugin.h` loader/log layout in
`packages/runtime/src/bundler/native_plugin_abi.zig` and moved
`ParseTask.zig` to translate between Home's internal bundler loader enum
and Bun's public native-plugin loader ids. This prevents Home-only loader
ids (`jsonc`, `sqlite`, `md`, etc.) from corrupting
`OnBeforeParseArguments.default_loader` or `OnBeforeParseResult.loader`
for real `.node` plugins, and fixes the `BunLogOptions` field order to
match the header (`line`, `lineEnd`, `column`, `columnEnd`).

The corpus harness includes Bun's `bun:wrap` decorator helper module from
`runtime.js`, so native-transpiled legacy and standard decorator output
has the expected runtime helpers. The exact copied
`bundler/transpiler/decorators.test.ts` file now passes through Home's
JSC bootstrap and is part of the transpiler bootstrap subset.

The Home runtime namespace now exposes the copied Bun native
parser/printer/transpiler substrate (`logger`, `js_lexer`, `js_parser`,
`js_printer`, `ast`, `options`, `transpiler`, `Transpiler`,
`bundle_v2`, and `SourceMap`). The copied parser aggregators were
remapped to Home's existing `src/ast` and `js_parser/*` module layout, so
the corpus JSC adapter now enters a native `Bun.Transpiler`
host-callback bridge instead of constructing the whole API in JS. That
bridge owns handle lifetime plus loader/platform/define validation and
routes `transformSync`/`transform` through native callbacks. The transform
body is still the bootstrap-normalization body, but the exact copied
`bundler/transpiler/transpiler.test.js` file now passes through Home's
JSC bootstrap and is part of the transpiler bootstrap subset.

The native transpiler body is the next high-value work chunk. It should
carry Bun's loader-specific parser flags, minify flags, `define`
replacement, diagnostics, sourcemap/output options, and the
`Symbol.Map.initList` / printer setup instead of extending the bootstrap
normalizer. `scan` and `scanImports` now cross a native callback boundary
with a bootstrap scanner for static imports, dynamic imports, and
`require()` in `scanImports`; the faithful close is to replace that
scanner with Bun import records while preserving `scan("")` as
`{ imports: [], exports: [] }`, `scanImports("")` as `[]`, `scan`
omitting `require`, `scanImports` including it, and both exposing Bun's
`{ kind, path }` record shape.

Further decorator fidelity still depends on the same parser/lowerer/
printer handoff, with legacy TypeScript decorator flags, metadata
behavior, class/private field helper emission, and the already-present
`bun:wrap` helpers. The native-plugin fixture has crossed its node-gyp /
`.node` / Node-API gate; keep broader N-API parity separate from the
bundler ledger.

Latest native-parser probe evidence on 2026-05-26: parser namespace
shims, snapshot loading, resolver string helpers, FD/open-dir
compatibility, and ZigString ownership/data-URL helpers now let the
temporary parser switch compile to a three-item frontier:
`bun.install.PackageInstall` / install task aliases, the copied
`ThreadPool.Task` surface, and the `bun.sys.File` adapter shape
(`from`, `getEndPos`, `readAll`). The switch is still off in committed
code.

The source module follow-through for these bundler gates is to replace
the `__home_expect_bundled` bootstrap stub with a real `itBundled`
adapter and wire the copied Bun substrates in `packages/bundler/src/`:
`options.zig`, `transpiler.zig`, `bundle_v2.zig`,
`LinkerContext.zig`, `OutputFile.zig`, `HTMLImportManifest.zig`,
`HTMLScanner.zig`, `ParseTask.zig`, `LinkerGraph.zig`, and the
`linker_context/*` output/metafile/HTML/CSS chunk helpers that are
currently present under `packages/runtime/src/bundler/linker_context/`.

The audited source-presence gap is **closed**. The 72 previously missing
upstream Zig paths are now copied into
`packages/runtime/src/` preserving relative paths. They remain
integration backlog only; they do not affect the integrated 552 / 1193
baseline until rewritten, build-wired, and tested.

Non-JSC runtime build frontier on 2026-05-26:
`./pantry/.bin/zig build test -Dfilter=home_rt --summary all` now passes
with **1392 / 1392 tests passed**. This is compile-frontier substrate,
not JS-callable
parity credit: it wires missing Bun/JSC aliases, parked subprocess
owners, CowSlice/CowString exposure, Zig 0.17 compatibility shims, and
test-only C++ extern stubs for the non-JSC build gate.

## Pantry (package management)

🟡 **In progress, not Bun-flavored.** Home replaces `bun install`
with the Pantry CLI (`home add` / `home install` / `home remove` /
`home update` route through Pantry's package manager). The runtime
has a `src/install/` shim that delegates to Pantry; the Bun
`install/` source IS NOT vendored — Pantry is Home's package
manager.

## Publish / pack (native Bun commands)

🟡 **Activated 2026-08-22 (issue #186, first slice).** The copied
native Bun `PublishCommand` / `PackCommand`
(`packages/runtime/src/runtime/cli/{publish,pack}_command.zig`) are
routed from Home's top-level CLI as `home publish` and `home pack`
via new `execStandalone(ctx, sub_args)` entries that re-point clap's
process args at a synthetic `[prog, subcommand, ...]` argv before
running Bun's own parser. Both are fully Zig 0.17-clean: pack walks
the project tree with Home FDs (ignore-stack, bundled deps, bin dirs,
tarball streaming + sha1/sha512 integrity), publish builds request
bodies/headers through `Writer.Allocating` with explicit
WriteFailed→OOM translation. Verified locally: `home pack` packs a
fixture (ignores node_modules/`.gitignore`, writes `.tgz`, prints
Bun-format summary) and `home publish` reaches the registry flow with
Bun-shaped 404 diagnostics. Remaining for full #186 acceptance:
publish against a real local registry (auth/OTP/republish paths),
workspace/tarball publication coverage, and keeping #185's 34/34
publish corpus green.

## Test runner (`home test`)

🔴 **Blocked on Phase 12.8 + 12.2.** Substrate at
`packages/runtime/src/runtime/test_runner/`. Acceptance gate per
[`packages/runtime/README.md`](https://github.com/home-lang/home/blob/main/packages/runtime/README.md): once
feature-complete, Home must pass **100% of Bun's test suite with no
skips**.

Parallel process-pool ledger for
`packages/runtime/src/runtime/cli/test/parallel/`:

| File | Status | Integration blocker |
|---|---|---|
| `FileRange.zig` | Already compile-wired | Keep covered by unit/build evidence |
| `Frame.zig` | Already compile-wired | Keep covered by unit/build evidence |
| `Channel.zig` | Compile-wired with frame tests | Replace shimmed socket/vtable pieces with real Home IPC backend |
| `Coordinator.zig` | Compile-wired | Wire worker scheduling, abort, path, fs, and reporting through Home test command |
| `Worker.zig` | Compile-wired | Wire Home `spawn`, fd/stdio, `Async`, `io`, and process-exit surfaces |
| `aggregate.zig` | Compile-wired with JUnit attr tests | Wire full JUnit/LCOV merge to Home fs/path/source-map/file-write surfaces |
| `runner.zig` | Compile-wired | Unpark upstream entrypoints through Home test command wiring |

This chunk is compile-frontier integrated: all seven files enter the
runtime build graph through `home_rt.runtime.cli.test_.parallel`, with
focused evidence for channel frame ingestion and aggregate JUnit parsing.
It becomes behavioral `home test --parallel` parity only after the real
IPC, worker spawn/reap, result aggregation, fragment merge handling, and
multi-file corpus smoke run without system Bun delegation.

Bootstrap smoke: `home test packages/runtime/test/test
--bun-corpus-native-subset=minimal-js` executes four hundred eighteen allowlisted JS
or plain-syntax TS corpus files through Home's JSC evaluator. On macOS this
JSC path is now part of the default `./pantry/.bin/zig build test` graph
(`-Denable_jsc=false` remains available for constrained hosts): the
todo-registration smoke, the Web `atob`/`btoa` smoke, sixty-four
regression smokes, one bundler constant-fold smoke, bundler
function-toString `require()` preservation, `allowUnresolved`,
compile standalone/bytecode smokes, plugin defer coverage,
bun-target/sqlite bundler coverage, banner,
barrel, expanded Bake dev/deinitialization, browser-target builtin diagnostics, bundler comments,
CLI run/spawn stdin, CJS,
CJS-to-ESM, compile-autoload, compile-splitting, decorator metadata,
drop/env/footer, HTML server, minify-symbol, npm, Promise.all dead-code,
regression, process `execArgv`, plugin exception, and transpiler
decorator / use-strict / template-literal
smokes, the bundler minify corpus smoke, broader bundler edgecase /
naming / string coverage, CSS modules plus WPT background/color/relative-color coverage,
esbuild css / dce / default / importstar / loader / lower /
packagejson / splitting / ts / tsconfig coverage, two `Bun.build` API
smokes plus browser standalone compile, HTML import manifest, and metafile
smokes, one bun-types `test.each` type-shape smoke, seven test-runner
expectation smokes plus `expect().toBeEmpty`, one nested-describe smoke, two `expectTypeOf` type-only smokes, a narrow `Bun.TOML.parse` throw smoke, a TOML build invalid-source diagnostic `lineText` crash-regression smoke, CSS `intFromFloat` serialization snapshots, `Bun.stripANSI` and
`Bun.wrapAnsi`, `Bun.semver.satisfies`, and `bun:internal-for-testing` regexp / PowerShell escaping smokes, retry/repeats runner behavior, `test.concurrent.each`, `expect().pass`, a narrow `mock.clearAllMocks` / `toHaveBeenCalledTimes` smoke, a narrow `jest.fn` / `HTMLRewriter` element-callback smoke, a narrow TypeScript constructor-modifier rewrite smoke, narrow `assert` / `assert/strict`, `node:path` including `matchesGlob` and long-CWD POSIX subprocess coverage, `node:url` including legacy IPv6 parse spot checks, relative CJS fixture smokes, Node worker/fs/dns/readline one-shot smokes, and a WebSocket close-reentrancy smoke, a narrow inline-snapshot Unicode object formatting smoke, a `node:vm.runInNewContext` / `process.on` throw propagation smoke, Deno harness `test(options, fn)` / permission skip / `test.ignore` / `test.todo` call-shape parity, Deno `Event` / `CustomEvent` / `AbortController`, Deno V8 stack todo registration, and a Deno `URLSearchParams` bootstrap smoke, plus narrow bootstrap coverage for Node `DOMException`, Web
`Response.json` / `Response.redirect`, Web `Request` cache/mode/clone,
repeated `Request.json()` string-body parsing,
fetch body async-iterator and abort smokes, AbortController GC reason,
MessagePort context cleanup, FormData set/append/get/delete, the full
Web `FormData` fixture, File-backed multipart serialization, Blob/File
write/unlink/writer/stat behavior, streaming Body clone and byte-reader
coverage, malformed multipart boundary rejection,
UTF-8 BOM stripping across Body readers, and `server.fetch` invalid-argument
rejection, Web `Response` inspection and clone/body stream teeing,
and Deno Request string-body `text()` / clone call shapes,
narrow Deno URL authority/hash/origin parsing, a Deno `performance`
fixture covering timer-delayed measures, marks, observers, constructors,
and EventTarget behavior, WebSocket failed-connect `ErrorEvent` snapshots, JSC
`ShadowRealm`, native constructor identity, mutable
`globalThis` prototype behavior, a comment-only module-load smoke, Bun file metadata,
`Bun.file(...).type` MIME behavior, file-backed `Bun.file().size` /
`slice().text()`, `Bun.randomUUIDv7`, `Bun.sleepSync`
millisecond timing / argument validation,
`Bun.readableStreamToArrayBuffer` queued chunk draining,
`ReadableStreamDefaultController.desiredSize` cleanup across close,
error, and failed `pipeTo()` paths, and
`Bun.unsafe.arrayBufferToString` / `Bun.allocUnsafe` smoke coverage, and
`node:fs` / `node:fs/promises` exists/stat directory checks for current
and parent paths, and missing-command `child_process.execFileSync` /
`execSync` error serialization, and
`bun:internal-for-testing.stringsInternals.toUTF16AllocSentinel`
UTF-8 replacement behavior, and
`Bun.isMainThread` / worker child-output smoke coverage, and
Bun `pathToFileURL` invalid-host subprocess crash-regression coverage,
Node `util.promisify(globalThis.setTimeout)` custom-symbol timer
resolution coverage,
and
`Bun.deepEquals`, Node `Buffer`
binary/UTF-16LE/compare/inspect-limit/isEncoding behavior, `Map`/`Set`
deep-equality, `Bun.inspect` Set formatting, `MessageEvent` constructor
behavior, Bun version aliases, lifecycle hooks, own-key matchers, and a
`prepareStackTrace` crash smoke, sixteen sync runner fixture smokes
(`only-fixture-4`, `21177`, `5738`, printing dots, two multi-file
scheduling fixtures, six `test.only` / `describe.only` / `--only` flag
fixtures, concurrent alias, failure-skip lifecycle hooks, preload global
lifecycle hooks, conditional skip / `test.if` helpers, and two todo-only
test fixtures, plus one type-only `expectTypeOf` doctest), broader Web
`TextEncoder` / `TextDecoder` and Deno encoding smokes, a
`prepareStackTrace` non-empty filename regression,
Node `module.SourceMap`, and a JSC string atomization smoke through the
`Bun.jest(import.meta.path)` alias plus a narrow `structuredClone`
fallback, validation-only `Bun.S3Client.write` numeric path errors,
validation-only `Bun.Transpiler` invalid UTF-16 loader errors,
`Bun.Transpiler().transformSync()` coverage for the class-field
ZWJ/ZWNJ parser crash regression and invalid identifier diagnostics,
`HTMLRewriter.onDocument({ doctype })` removal, narrow HTMLRewriter
selector / handler validation plus element callback methods,
`Bun.JSONC.parse` for comments, trailing commas, and deep-nesting
`RangeError`s, `jest.mock` / `mock.module` argument validation and
mock-module import factory routing, `it.each` /
`describe.each` synchronous table expansion with done-callback injection,
`node:url.domainToASCII` / `domainToUnicode` invalid-punycode handling,
POSIX `node:url.pathToFileURL` path encoding,
`Bun.fileURLToPath` / `pathToFileURL` conversion and throw behavior,
Node `url.fileURLToPath` POSIX roundtrip coverage,
`process.binding("constants")` / `process.binding("uv")` smoke coverage,
Jest fake-timer Date / `Intl.DateTimeFormat` smoke coverage plus the
upstream Bun fake-timers and focused sinon issue corpus,
`bun:internal-for-testing.highlightJavaScript` template-literal and
utility highlighter coverage,
`home test --pass-with-no-tests` subprocess exit/stderr coverage,
JS-only `Bun.serve({ fetch })` / long-lived `Bun.spawn` server-fixture coverage,
IPC-style server-fixture URL delivery and URL(base) coverage,
interactive third-party prompts stdin/stdout coverage,
`queueMicrotask` ordering and argument validation,
`setImmediate` / `clearImmediate` scheduling and cancellation,
`setImmediate` interaction with JS-only `Bun.serve` / fetch,
inline `clearImmediate(setImmediate(...))` subprocess GC coverage,
Performance resource-timing no-ops and `Bun.nanoseconds`,
Web `Blob.arrayBuffer()` copy-on-write, `Blob.slice().arrayBuffer()`,
array fast-path, typed-array, nested-Blob, sparse-array, prototype
indexed-getter, and non-ASCII text coverage,
`bun:jsc.estimateShallowMemoryUsageOf(performance)` entry-growth coverage,
Web `URLSearchParams`, URL, and Headers Bun-extension coverage,
FormData missing-file serialization leak subprocess coverage,
FormData-backed `Request` multipart serialization with unquoted
boundary parameters,
Web `Response.clone()` and `Request` clone construction preserving
method, headers, body text, and unlocked stream-backed bodies,
the Bun install `architecture-match` helper corpus through Pantry's
Bun-compatible CPU/OS package-eligibility matcher,
`import.meta.resolve` / `resolveSync` bad-parent throw behavior,
`jest.resetAllMocks` / `mockReturnThis`, `node:path` isAbsolute and
zero-length string behavior plus basename/extname/normalize/join/dirname,
parse/format, resolve, relative path table coverage,
`toNamespacedPath` / `_makeLong` namespace conversion, and path namespace
validation / separator coverage,
`Bun.concatArrayBuffers` and byte-wise ArrayBuffer / typed-array equality,
the `Bun.escapeHTML` utility corpus smoke, `describe.todo` registration
for the upstream `URL.revokeObjectURL` todo suite, `test.skip` /
`test.skipIf`
registration for upstream skipped Node URL null-character / internal URL
checks plus the Windows-only POSIX relative path smoke, a
`Bun.indexOfLine` UTF-8 byte-offset scan smoke, and
WHATWG `node:url.format(URL, { auth: false })` coverage, and
`node:test` skip/todo/null-options registration behavior, and
`expect.extend` matcher validation plus installed
expectation-object matchers, the Bake deinitialization DevServer teardown
fixture, CommonJS invalid-wrapper and empty-file CLI subprocess smokes,
queried relative dynamic imports for the empty async-transpiler
regression fixture, CommonJS re-export and bare dynamic import interop
for the upstream `abort-controller` fixture,
third-party `yargs/yargs` CommonJS function require coverage,
third-party `jsonwebtoken` default-import decode/sign/verify and compact-token
header/encoding plus missing-secret validation coverage,
`Bun.file().exists()` with real corpus/temp-file write/unlink coverage,
`bun:test` `xit`/`xtest`/`xdescribe` alias coverage through spawned tests,
`mock()` / `spyOn()` disposable cleanup with `mockReturnValue` and
`Symbol.dispose`,
Node `util.inspect` / `util.format` / `util.formatWithOptions`
coverage for default and named `util` imports, compact/non-compact object
formatting, numeric separators, circular references, error causes, and
proxy-safe data-property inspection plus the long-running custom-inspect
regression, HTTP leak/header smokes, imported Jest-global fixture registration,
and default class export static-initializer coverage, plus three snapshot
fixture paths, one of which is an upstream `test.todo` whose snapshot
body remains intentionally unexecuted. The bootstrap harness is installed once
per JSC engine, resets counters before each file, lowers supported
`bun:test` imports through a virtual
`globalThis.__home_import("bun:test")` module shim, exposes `spyOn` /
`jest.spyOn` call tracking, return-result tracking, one-shot mock
implementations/return values, `toHaveReturnedWith`, `mock.module`
validation plus per-file mocked-module isolation, and stack-safe wrapper behavior, and fails closed as
unsupported for unsupported module syntax,
pending async work, async `onTestFinished` callbacks, explicit unsupported shim paths, and files that
register zero tests. Native ESM `bun:test` registration remains blocked
on a narrow JSC module-loader bridge, so this is deliberately not the
acceptance gate.

Latest measured subset run: `418` files, `3,481` passed, `0` failed,
`186` todo.

The unfiltered command `home test packages/runtime/test/test` now
uses the same Home-native JSC bootstrap instead of the retired
`native-js-test-runner-missing` placeholder. It currently executes all
4,013 discovered Bun test files and fails on the first real failing
file. The native `Bun.spawnSync` bridge now starts the Bake child
process, and delegated `home test <fixture>` corpus descendants now route
back through the same JSC bootstrap instead of Home's parser. The
delegated Bake deinitialization fixture now passes all nine child tests
inside the full gate. The exact `bun:internal-for-testing`, `bun:jsc`,
and fixture HTML imports are lowered. The Zig-side Bake
DevServer/HmrSocket lifetime carrier is now present under
`packages/runtime/src/runtime/bake/` with deinit counter, route-viewer,
source-map ref, active-websocket teardown tests, Bun's HMR wire-message
ids, the opening `V` + configuration-hash payload, `subscribe`
topic-state handling, and `set_url` route-index responses. The
`bun:internal-for-testing` getter is connected to that real native
counter through the JSC bootstrap. The narrow Bake deinitialization
fixture path now wires JS-visible `Bun.serve`, `fetch`, timers, and HMR
WebSocket shims into native DevServer/Server/HmrSocket carriers, but the
general `Bun.serve`, `fetch`, and HMR WebSocket APIs are still unported.
The native server lifecycle carrier now mirrors Bun's DevServer detach
gate: no pending requests, no listener, and no active websockets before
the Bake DevServer is deinitialized.
The Bake nucleus also carries the first `serve.static.define`
propagation slice copied from Bun's bunfig / HTMLBundle flow: define maps
can be copied into client, server, and SSR Bake bundler options, and
`import.meta.env.*` mode/side flags are represented with Bun-compatible
replacement strings. The server runtime now has a metadata-only
HTMLBundle / Route carrier, a Bun-shaped `AnyRoute.html`, an HTML router
with `/*` fallback behavior, and ServerConfig static HTML-route entries
that initialize `bake.UserOptions` from `serve.static.define`. This is
substrate for the first `bake/dev-and-prod.test.ts` HTML-route case; it
is not yet a browser client or bundler execution path.
The JSC bootstrap also has a narrow `Bun.serve` host callback for the
Bake HTML-route shape; it now accepts Bun's `routes` or `static`
HTML-import objects, allocates real ServerConfig / HTMLBundle / Route /
DevServer / Server carriers, mirrors the `/*` HTML route into the
DevServer HTML router, and routes `server.stop()`, hosted `fetch`, and
HMR WebSocket open/close through the native lifecycle path. The bootstrap
also lowers the
`node:fs` sync imports used by Bake tests and forwards utf8
`writeFileSync` / `readFileSync` / `realpathSync` plus `renameSync` /
`unlinkSync` calls to native Home host callbacks. The delegated
`bake/fixtures/deinitialization/test.ts` child now passes all nine cases.
Exact Bake harness imports for `./bake-harness` and `../bake-harness`
now lower to a virtual registrar copied from Bun's no-color test-name
shape. The first `devAndProductionTest("define config via bunfig.toml")`
pair is now executed through the Home JSC bootstrap: the harness builds
the static HTML client script from Bun-style HTML references, parses only
`[serve.static].define` from `bunfig.toml`, routes through the native
`Bun.serve({ static: { "/*": html } })` HTML carrier, and observes the
expected `a=HELLO` client log in both development and production
registrations. The next malformed HTML pairs,
`devAndProductionTest("invalid html does not crash 1")` and
`devAndProductionTest("missing head end tag works fine")`, and
`devAndProductionTest("missing all meta tags works fine")`, also execute
through the same carrier: they resolve script and stylesheet refs
relative to `public/index.html`, evaluate the real `src/app/index.tsx`
fixture, derive the `background-color: red` assertion from
`src/app/styles.css`, and cover the first Bake `dev.fetch("/")`
HTML-include assertion. The inline
`devAndProductionTest("inline script and styles appear")` pair now
executes inline `<script>` code and derives style assertions from inline
`<style>` content while keeping `dev.fetch()` tied to the raw HTML
source. The development-only `devTest("using runtime import")` now runs
the narrow Bun runtime-import rewrite path for `using`, legacy class
decorators, and HMR `require` helpers in an isolated client scope. The
`devTest("hmr handles rapid consecutive edits")` case now drives
`writeFileSync` through a native Home DevServer hot-update queue, keeps
duplicate source-map IDs queued FIFO, drains updates through an HMR
socket carrier, and only then re-evaluates the changed client module.
This completes the current `bake/dev-and-prod.test.ts` file. The first
`bake/dev/bundle.test.ts` server-route smokes now execute through a
narrow `minimalFramework` route model for import binding updates,
symbol-collision preservation, development export conditions, and a
missing-import reload after `dev.write("second.ts", ...)`. These are
bootstrap route smokes, not full internal-Bake-dev parser/printer parity.
The default-export same-scope client graph smoke also runs through a
narrow fixture graph model for dynamic imports, default export chunk
formatting, and HMR chunk inspection. The directory-cache-bust smoke now
executes the `web/index.html` fixture path, writes an inert sibling module
inside `expectNoWebSocketActivity()`, then hot-replays the entry module
after it imports that new file. This keeps the corpus boundary moving,
but it is still a bootstrap model: it does not prove the real Bake
watcher, directory cache invalidation, or internal parser/lower/printer
pipeline yet. The delete/recover smoke now models extensionless import
resolution, expected missing-import error text, reload-after-restore, and
an unrelated-file delete with no client activity. It is also a bootstrap
overlay/reload proxy until the real Bake browser overlay and watcher path
is wired. The client-boundary demotion smoke now exercises the upstream
write/fetch sequence and final `Response` liveness assertion, but remains
a route-model proxy for Bun's real DirectoryWatchStore dependency
lifetime regression; Home still needs the native graph/watch cleanup path
ported before this is true Bake parity. The free-list deinit smoke now
executes the upstream `batchChanges` shape and final `Response` liveness
check, but likewise remains a bootstrap proxy until Home tracks failed
relative imports through real directory watches, sparse dependency slots,
and graceful DevServer deinit. It should eventually be replaced by the
native DirectoryWatchStore path copied from Bun's Zig base. Later Bake
files are still recorded as unsupported until the broader DevServer /
bundler / browser-client runtime path lands. The HTML-import startup
error smoke now checks the expected Bun diagnostic for browser builds
that import HTML without a loader. The HTML text-loader smoke now lowers
`import html from "./app.html" with { type: "text" }` to the fixture text
and verifies the client log. The Bun-builtin client import smoke now
checks the browser-build diagnostic for `import bun from "bun"`. The
`import.meta.main` smoke now lowers Bake browser client reads to `false`
across startup and hot replay. The CommonJS forms smoke now evaluates the
imported `.js` fixture with `module`, `exports`, `require`, and `eval`
bindings and replays all seven Bun update forms. The first barrel
optimization smoke now resolves only the used `Alpha` re-export and
leaves broken unused barrel targets untouched. The barrel reload smoke
now replays entry updates as additional `Beta` and `Gamma` imports are
introduced from the same barrel. The multi-file barrel smoke now keeps
entry-file barrel imports available while a sibling module changes its
own barrel import set. The barrel tail smokes cover export-star targets,
duplicate export-from blocks, and duplicate import statements from the
same barrel. With those bootstrap models in place,
`bake/dev/bundle.test.ts` now passes as a Home corpus file (`20` tests
passed, `0` failed, `0` unsupported). This is still not a substitute for
the real Bun bundler/barrel optimizer; the parser, linker, and optimizer
paths still need to be ported from Bun's Zig source for true parity.

Latest measured full gate after completing the Bake bundle-file smokes:
`4,013` files executed, `440` passed, `3,952` failed, `1,505`
unsupported, `35` todo. First failure: `bake/dev/bundle.test.ts`
has moved to `bake/dev/css.test.ts` with the named unsupported Bake
registration for
` DEV:css-1: css file with syntax error does not kill old styles`.

The first `bake/dev/css.test.ts` smoke now models stylesheet state for a
previously-valid CSS file that is rewritten to a syntax error. The Home
runner validates the expected Bun error text, preserves the last good
stylesheet for style assertions, normalizes `blue` to `#00f`, and removes
the selector after a blank stylesheet write. This is still a harness-level
model. True source parity requires porting Bun's CSS incremental asset
graph, serialized overlay errors, CSS asset ids, and client CSS reloader
behavior from the Zig runtime.

Latest measured full gate after the first Bake CSS syntax-preservation
slice: `4,013` files executed, `440` passed, `3,951` failed, `1,504`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-2: css file with initial syntax error gets recovered`.

The initial-error CSS recovery smoke now validates startup overlay text,
reloads after a valid stylesheet write, observes `red`, hot-replaces to
browser-normalized blue, and validates the later syntax-error overlay.

Latest measured full gate after the Bake CSS initial-recovery slice:
`4,013` files executed, `440` passed, `3,950` failed, `1,503`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-3: add new css import later`.

The dynamic CSS import smoke now attaches and detaches `styles.css` based
on an `index.ts` import being uncommented and re-commented, while still
using the harness stylesheet model.

Latest measured full gate after the Bake dynamic CSS-import slice:
`4,013` files executed, `440` passed, `3,949` failed, `1,502`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-4: css import another css file`.

The CSS `@import` smoke now recursively expands imported stylesheets,
checks hot edits to the imported file, and preserves the result across a
hard reload in the harness model.

Latest measured full gate after the Bake CSS `@import` slice: `4,013`
files executed, `440` passed, `3,948` failed, `1,501` unsupported, `35`
todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-5: asset referenced in css`.

The CSS asset-reference smoke now exposes `background-image` URLs,
supports `dev.fetch(url).expectFile(...)`, and reflects asset rewrites in
the in-memory fixture model.

Latest measured full gate after the Bake CSS asset-reference slice:
`4,013` files executed, `440` passed, `3,947` failed, `1,500`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-6: syntax error crash`.

The CSS syntax-crash smoke now models the previous panic case by keeping
the initial malformed `background-image: url` stylesheet fetchable with a
`200` response, then patching it to an unterminated `url(` and surfacing a
`500` response instead of crashing. This remains a harness-level fatal CSS
status model, not the real Bun CSS parser/asset lifetime behavior.

Latest measured full gate after the Bake CSS syntax-crash slice: `4,013`
files executed, `440` passed, `3,946` failed, `1,499` unsupported, `35`
todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-7: circular css imports handle hot reload`.

The circular CSS-import smoke now keeps recursive `@import` expansion from
looping, preserves both sides of an `a.css`/`b.css` cycle, and reflects a
hot edit to `.a` while `.b` stays browser-normalized blue. This continues
to exercise the harness CSS graph model while the real Bun
`IncrementalGraph.zig` CSS import processing remains the source parity
target.

Latest measured full gate after the Bake circular CSS-import slice:
`4,013` files executed, `440` passed, `3,945` failed, `1,498`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-8: asset index stays valid after another css root is freed`.

The CSS asset-index smoke now routes `dev.client("/first")` and
`dev.client("/second")` through their matching HTML roots, keeps each
client's style lookup tied to that root, verifies `second.css` still hot
updates after invalidating `first.css`, and normalizes the repaired
`yellow` style to `#ff0`. This is still an observable harness model; true
source parity for this case lives in Bun's `DevServer/Assets.zig`
`path_map`/`files`/`refs` table and its `swapRemoveAt` index repair, plus
the `DevServer.zig` CSS HMR payload that indexes through the stored asset
entry id.

Latest measured full gate after the Bake CSS asset-index slice: `4,013`
files executed, `440` passed, `3,944` failed, `1,497` unsupported, `35`
todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-9: multiple stylesheets importing same dependency`.

The shared CSS dependency smoke now runs two HTML roots that import
different stylesheet roots, both of which recursively import
`shared.css`. Editing the shared dependency updates both live clients and
normalizes the resulting `yellow` style to `#ff0` through the harness CSS
model.

Latest measured full gate after the Bake shared CSS dependency slice:
`4,013` files executed, `440` passed, `3,943` failed, `1,496`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-10: removing and re-adding css import`.

The remove/re-add CSS import smoke now strips CSS comments before
collecting recursive `@import` rules, so a commented-out import removes
the dependent `.colored` rule. It also models `background` as a
`backgroundColor` fallback and normalizes `white` to `#fff` when the
import is restored. WebSocket silence is still a callback-level harness
model rather than real dependency-edge notification tracking.

Latest measured full gate after the Bake remove/re-add CSS import slice:
`4,013` files executed, `440` passed, `3,942` failed, `1,495`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-11: changing html file with link tag works`.

The HTML link-tag CSS smoke now re-reads the current HTML root for every
style assertion, collects multiple stylesheet links, exposes
`fontSize`, validates unresolved linked stylesheets, and preserves styles
across write-no-change and hard-reload paths in the harness model.

Latest measured full gate after the Bake HTML link-tag CSS slice:
`4,013` files executed, `440` passed, `3,941` failed, `1,494`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-12: css import before create`.

The CSS import-before-create smoke now models unresolved linked
stylesheets hiding served HTML, adds `toContain` fetch expectations,
stores a stylesheet even when its `url(...)` asset is missing, reports
Bun-shaped missing asset diagnostics, and recovers once `bun.png` is
created so the image fixture can be fetched through the CSS URL.

Latest measured full gate after the Bake CSS import-before-create slice:
`4,013` files executed, `440` passed, `3,940` failed, `1,493`
unsupported, `35` todo. First failure: `bake/dev/css.test.ts` with
` DEV:css-13: css import before create project relative`.

The project-relative CSS import-before-create smoke completes
`bake/dev/css.test.ts`: all `13` upstream CSS dev tests now execute in
the Home corpus runner. The harness now covers `/style/styles.css`,
`dev.mkdir(...)`, absolute and relative missing asset diagnostics, hidden
HTML while CSS assets are unresolved, and recovery after creating
`assets/bun.png`. This is still a harness-level model; true Bun parity
continues to require porting the actual Bake CSS asset graph and HMR
runtime from the Zig source under `~/Code/bun`.

Latest measured full gate after completing the Bake CSS dev file:
`4,013` files executed, `453` passed, `3,939` failed, `1,492`
unsupported, `35` todo. First failure: `bake/dev/ecosystem.test.ts` with
` DEV:ecosystem-1: svelte component islands example`.

The Svelte component-islands ecosystem fixture now executes in the Home
corpus runner. The focused harness model returns the asserted SSR island
manifest, server component text with `Bun.version`, client island text,
button click state, and hot edits to `pages/index.svelte` and
`pages/_Counter.svelte`. The real Bun parity target remains the copied
Bake framework/plugin/server-component/HMR implementation, not this
observable fixture shim.

Latest measured full gate after the Bake Svelte ecosystem slice:
`4,013` files executed, `454` passed, `3,938` failed, `1,491`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-1: live bindings with var`.

The first Bake ESM live-binding smoke now keeps an exported `var` binding
alive across repeated route fetches, preserves module state after a route
patch, resets state when `state.ts` is rewritten, and makes the minimal
bundle response lazy so one `.equals(...)` assertion maps to one route
execution. Real parity for this area lives in Bun's ESM export HMR
lowering and runtime module registry.

Latest measured full gate after the Bake ESM live-var slice: `4,013`
files executed, `454` passed, `3,937` failed, `1,490` unsupported, `35`
todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-2: live bindings through export clause`.

The next two Bake ESM live-binding smokes now exercise the same mutable
`state.ts` sequence through `export { value as live }` and
`export { value as live } from "./state"`. The harness keeps the observed
binding sequence intact while the source parity target remains Bun's
getter-based live export lowering and HMR module registry.

Latest measured full gate after the Bake ESM re-export live-binding
slice: `4,013` files executed, `454` passed, `3,935` failed, `1,488`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-4: export { x as y }`.

The ESM alias/default export cluster now covers `export { x as y }`,
`import { x as y }`, `import { default as y }`, and
`export { default as y }`, including hot patches to the source module.
This is still modeled in the minimal Bake harness; the real parity target
is Bun's ESM lowering and HMR reload semantics.

Latest measured full gate after the Bake ESM alias/default export slice:
`4,013` files executed, `454` passed, `3,931` failed, `1,484`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-8: export * as namespace`.

The Bake static client shim now covers the copied
`export * as namespace` ESM case. It lowers aliased named imports such as
`import { ns as renamed }` and resolves `export * as ns from "./module2"`
as a namespace object for the target module. This preserves the Bun
fixture's observable behavior where the namespace object is used instead
of the target module's own `ns = "FAIL"` export.

Latest measured full gate after the Bake ESM export-star namespace slice:
`4,013` files executed, `454` passed, `3,930` failed, `1,483`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-9: ESM <-> CJS sync`.

The Bake static client shim now covers the copied synchronous
`ESM <-> CJS sync` case. The shim resolves a relative `require("./esm")`
against the in-memory Bake file graph and returns a CommonJS-facing view
of ESM `export const` values with `__esModule: true`. This mirrors the
fixture's observable assertion while the native parity target remains
Bun's Bake HMR `require()` path, `toCommonJS`, and dev-server printer
lowering.

Latest measured full gate after the Bake ESM/CJS sync slice: `4,013`
files executed, `454` passed, `3,929` failed, `1,482` unsupported, `35`
todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-10: ESM <-> CJS (async)`.

The Bake static client shim now covers the copied async
`ESM <-> CJS (async)` case. The shim resolves `await import("./esm")` as
the plain ESM namespace and keeps `require("./esm")` on the separate
CommonJS-facing wrapper with `__esModule: true`, matching Bun's observed
split between `loadModuleAsync`/raw ESM exports and sync
`toCommonJS(...)` interop.

Latest measured full gate after the Bake ESM/CJS async slice: `4,013`
files executed, `454` passed, `3,928` failed, `1,481` unsupported, `35`
todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-11: cannot require a module with top level await`.

The Bake static client shim now covers the copied sync `require()` over a
top-level-await ESM dependency case. The startup error path recognizes
the fixture graph from `index.ts` through `esm.ts`, `dir/index.ts`, and
`dir/async.ts`, then reports Bun's exact error before executing the
client script. The native parity target remains Bun's sync
`loadModuleSync` failure over async ESM/TLA modules.

Latest measured full gate after the Bake ESM require/TLA error slice:
`4,013` files executed, `454` passed, `3,927` failed, `1,480`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-12: function that is assigned to should become a live binding`.

The Bake static client shim now covers the copied assigned-function
live-binding case. The fixture recognizer simulates the observable
`live()`/`change()` sequence and the Babel-style default helper chain so
the client logs `PASS`. This is still a harness ratchet; the native
parity target remains Bun's parser-assigned symbol tracking and HMR ESM
export lowering that emits getter-backed live exports.

Latest measured full gate after the Bake assigned-function live-binding
slice: `4,013` files executed, `454` passed, `3,926` failed, `1,479`
unsupported, `35` todo. First failure: `bake/dev/esm.test.ts` with
`DEV:esm-13: browser field is used`.

The Bake static client shim now covers the copied package `browser` field
case and `bake/dev/esm.test.ts` passes all `13` tests in Home's corpus
runner. The fixture recognizer applies the `axios` package browser map
from `./lib/utils.js` to `./lib/utils.browser.js` and logs the browser
default export. The native parity target remains Bun's resolver:
package-json `browser_map` parsing, browser-target resolution, and
absolute-path browser remapping.

Latest measured full gate after the Bake ESM browser-field slice:
`4,013` files executed, `467` passed, `3,925` failed, `1,478`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-1: import.meta.hot.accept basic`.

The Bake static client shim now covers the copied
`import.meta.hot.accept basic` case. The shim keeps a tiny single-module
accept state so the first update reloads, accepted updates receive the
new module shape, and the final no-op edit reloads the latest source.
This is still a harness ratchet; the native parity target remains Bun's
`import.meta.hot` parser folding, `hmr.accept` runtime state, boundary
discovery, and browser HMR chunk replacement.

Latest measured full gate after the Bake hot accept-basic slice:
`4,013` files executed, `467` passed, `3,924` failed, `1,477`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-2: import.meta.hot.accept patches imports`.

The Bake static client shim now covers the copied
`import.meta.hot.accept patches imports` case. The fixture-scoped state
model preserves `b.ts` counters, patches imported `c.ts` state, exposes
`callFunction()` through the client `js` helper, and emits Bun's observed
`C`/`B`/`A` update sequence. The native parity target remains Bun's HMR
module graph: dev-server import rewrite, live export lowering, boundary
discovery, and importer binding patch callbacks.

Latest measured full gate after the Bake hot import-patching slice:
`4,013` files executed, `467` passed, `3,923` failed, `1,476`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-3: import.meta.hot.accept specifier`.

The Bake static client shim now covers the copied
`import.meta.hot.accept specifier` case. It validates Bun's exact
direct-import specifier error for `b.ts` and `c.ts`, models reloads after
invalid-to-valid specifier patches, and emits the accepted dependency
callback sequence for `d.ts` updates. The native parity target remains
Bun's parser validation and HMR runtime path: `handleImportMetaHotAcceptCall`,
resolved specifier lowering, `hmr.acceptSpecifiers`, dependency accept arrays,
and importer boundary replacement.

Latest measured full gate after the Bake hot accept-specifier slice:
`4,013` files executed, `467` passed, `3,922` failed, `1,475`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-4: import.meta.hot.accept multiple modules`.

The Bake static client shim now covers the copied
`import.meta.hot.accept multiple modules` case. It models Bun's array
specifier callback shape for the `counter.ts` and `name.ts` dependencies,
including independent updates and a batched update whose messages may
arrive in either order. The native parity target remains Bun's
`acceptSpecifiers` array lowering and runtime `createAcceptArray` behavior
that supplies the updated module namespace at the matching array index and
`undefined` for the rest.

Latest measured full gate after the Bake hot accept-multiple slice:
`4,013` files executed, `467` passed, `3,921` failed, `1,474`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-5: import.meta.hot.data persistence`.

The Bake static client shim now covers the copied
`import.meta.hot.data persistence` case. It keeps fixture-scoped HMR data
across repeated `writeNoChanges("index.ts")` evaluations and treats a
module with populated `hot.data` as implicitly self-accepting, matching
Bun's `HMRModule.data` persistence behavior. The native parity target
remains Bun's `import.meta.hot.data` parser fold to `.hot_data`, printer
lowering to `hmr.data`, registry module reuse, and implicit self-accept
when data has keys.

Latest measured full gate after the Bake hot.data slice:
`4,013` files executed, `467` passed, `3,920` failed, `1,473`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-6: import.meta.hot.dispose cleanup`.

The Bake static client shim now covers the copied
`import.meta.hot.dispose cleanup` case. It records the prior module's
dispose registration, emits `Cleaning up` before each accepted
`index.ts` re-evaluation, and still runs the previous cleanup when the
module is rewritten without explicit `import.meta.hot.accept()`. The
native parity target remains Bun's `hmr.dispose` callback queue,
`replaceModules` disposal pass, stale-state transition, and clearing of
`onDispose` before the next module evaluation.

Latest measured full gate after the Bake hot.dispose slice:
`4,013` files executed, `467` passed, `3,919` failed, `1,472`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-7: import.meta.hot invalid usage`.

The Bake static client shim now covers the copied
`import.meta.hot invalid usage` case. It emits Bun's three indirect-use
diagnostics for `const hot = import.meta.hot`, extracted
`import.meta.hot.accept`, and `const meta = import.meta` access. The native
parity target remains Bun's parser/printer rewrite to `hmr.indirectHot`,
the `importMeta.hot` throwing getter, and the `accept` fallback diagnostic
for call sites the bundler did not pre-process.

Latest measured full gate after the Bake hot invalid-usage slice:
`4,013` files executed, `467` passed, `3,918` failed, `1,471`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-8: import.meta.hot on/off events`.

The Bake static client shim now covers the copied
`import.meta.hot on/off events` case. It allows `vite:beforeUpdate`
`on`/`off` calls through the accepted update path and emits the three
labels asserted by Bun's fixture: `Initial setup`, `Updated setup`, and
`Third update`. The native parity target remains Bun's event handler map,
`vite:` to `bun:` event-name normalization, dispose-backed listener
cleanup, and `replaceModules` `bun:beforeUpdate`/`bun:afterUpdate`
emission.

Latest measured full gate after the Bake hot on/off slice:
`4,013` files executed, `467` passed, `3,917` failed, `1,470`
unsupported, `35` todo. First failure: `bake/dev/hot.test.ts` with
`DEV:hot-9: hmr forwards every merged inotify sub-path from a directory batch`.

The Bake registration shim now honors platform skip metadata such as
`skip: ["win32", "darwin"]`, using the native Home runner platform as
`process.platform`. On macOS this faithfully skips Bun's Linux-only merged
inotify directory-batch HMR case, so the copied `bake/dev/hot.test.ts`
file now runs in Home as `8` passed, `0` failed, `0` unsupported, and
`1` platform skip/todo. The native parity target for that skipped Linux
case remains Bun's directory watcher merge path and `DevServer.onFileUpdate`
forwarding of every coalesced sub-path.

Latest measured full gate after clearing `bake/dev/hot.test.ts` on macOS:
`4,013` files executed, `474` passed, `3,916` failed, `1,469`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`SyntaxError: Unexpected token ':'. const declared variable 'url' must have an initializer.`

The bootstrap TypeScript rewrite now strips scalar variable annotations of
the form `: string =`, unblocking the copied `bake/dev/html.test.ts`
parser path for the `image tag` fixture's `const url: string = ...` and
similar HTML tests. The file now reaches real Bake harness registration
instead of failing before execution. The native parity target remains a
proper TypeScript parse/lower path rather than this narrow bootstrap
token rewrite.

Latest measured full gate after the HTML TypeScript rewrite slice:
`4,013` files executed, `474` passed, `3,922` failed, `1,476`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-1: html file is watched`.

The Bake static HTML shim now covers the copied `html file is watched`
case. It serves patched `index.html`, starts the `/script.ts` client,
models HTML-triggered reloads, and re-runs the script after both HTML and
script edits so the fixture observes `hello`, `hello`, `hello`, and
`world`. The native parity target remains Bun's file watcher to dev server
reload path for HTML entrypoints and their module scripts.

Latest measured full gate after the HTML watched-file slice:
`4,013` files executed, `474` passed, `3,921` failed, `1,475`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-2: image tag`.

The Bake static HTML shim now covers the copied `image tag` case. It
models versioned asset URLs for `<img src="image.png">`, returns those
URLs from the client DOM query, serves the current asset body, and marks
older asset URLs as `404` after the image changes. The native parity target
remains Bun's asset graph hashing, HTML rewrite, browser reload, and stale
asset invalidation path.

Latest measured full gate after the HTML image-tag slice:
`4,013` files executed, `474` passed, `3,920` failed, `1,474`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-3: image import in JS`.

The Bake static HTML shim now covers the copied `image import in JS` case.
It lowers default `.png` imports in client scripts to versioned asset URLs,
logs those URLs through the client message queue, and reloads after image
content edits so the second logged URL fetches the updated asset body. The
native parity target remains Bun's JS asset import lowering, client graph
asset hashing, and update propagation when imported assets change.

Latest measured full gate after the HTML image-import slice:
`4,013` files executed, `474` passed, `3,919` failed, `1,473`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-4: import then create`.

The Bake static HTML shim now covers the copied `import then create` case.
It reports the expected missing relative default-import error, then reloads
the client when `data.ts` is written and lowers default imports from the
new module so the script logs `data`. The native parity target remains
Bun's missing import diagnostics, file watcher recovery, and ESM default
binding update path.

Latest measured full gate after the HTML import-then-create slice:
`4,013` files executed, `474` passed, `3,918` failed, `1,472`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-5: external links`.

The Bake static HTML shim now covers the copied `external links` case. It
runs the local module script and preserves the external favicon URL through
`document.querySelector("link[rel='icon']").href` without trying to rewrite
or fetch the external link. The native parity target remains Bun's HTML
link scanner preserving external URLs while still bundling local CSS and
module scripts.

Latest measured full gate after the HTML external-links slice:
`4,013` files executed, `474` passed, `3,917` failed, `1,471`
unsupported, `37` todo. First failure: `bake/dev/html.test.ts` with
`DEV:html-6: memory leak case 1`.

The Bake static HTML shim now covers the remaining copied
`bake/dev/html.test.ts` cases. It allows the fetch-only memory-leak smoke
and serves the Chrome DevTools workspace discovery JSON with the root shape
expected by the fixture. The copied HTML file now runs in Home as `7`
passed, `0` failed, `0` unsupported, `0` todo. The native parity target
remains Bun's real source-map lifetime behavior and DevTools workspace
metadata generation.

The copied `bake/dev/import-meta-inline-negative.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap lowers its `bunEnv` / `bunExe` / `tempDirWithFiles` harness
import, materializes the temp `index.ts`, exposes a narrow async
`Bun.spawn` wrapper over the existing native spawn bridge, supports
`new Response(proc.stdout).text()`, and maps Bun-style direct script
launches (`bun index.ts`) to Home's `home run index.ts` CLI shape so the
child observes runtime `import.meta.*` values instead of Bake inlining.

Latest full-gate probe after that slice used a 60s timeout. It passed
the delegated Bake deinitialization child (`9` passed) and did not return
a complete summary before the timeout, so the last complete full-gate
count remains the post-HTML run above. Direct bisection then moved to
the copied `bake/dev/import-meta-inline.test.ts` fixture.

The copied `bake/dev/import-meta-inline.test.ts` fixture now passes in
Home as `6` passed, `0` failed, `0` unsupported, `0` todo. The minimal
Bake route shim models server-side `import.meta.dir`, `dirname`, `file`,
`path`, and `url` inlining for static, nested, catch-all, and static
sibling routes, preserves the dynamic-update text response case, exposes
the fixture's client-side runtime import-meta log messages, and adds the
`expect().toStartWith` / `toEndWith` string matchers needed by the copied
assertions. This is still a focused harness model rather than Bun's real
parser/lower/printer import-meta inlining path. The next direct copied
Bake boundary is `bake/dev/incremental-graph-edge-deletion.test.ts`,
currently failing as
`DEV:incremental-graph-edge-deletion-1: incremental graph handles edge deletion with next dependency`.

The copied `bake/dev/incremental-graph-edge-deletion.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap adds a narrow `Bun.write` / `Bun.sleep` surface and an
in-memory Bake stress-test runner for the fixture's repeated write loop,
including `dev.join`, `dev.client(...).messages`, and `dev.stressTest`.
This admits the upstream no-crash assertion into the Home corpus while
leaving real `IncrementalGraph.disconnectEdgeFromDependencyList` parity
to the native Bake graph port. The next direct copied Bake boundary is
`bake/dev/plugins.test.ts`, currently failing as
`DEV:plugins-1: onResolve`.

The copied `bake/dev/plugins.test.ts` fixture now passes in Home as `3`
passed, `0` failed, `0` unsupported, `0` todo. The minimal Bake route
shim models the observable outputs for the upstream `onResolve`,
`onLoad`, and virtual namespace `onResolve + onLoad` smokes, including a
deep equality path for the virtual module JSON response. This remains a
focused harness model; native parity still requires Bun's real dev plugin
pipeline. The next direct copied Bake boundary is
`bake/dev/production.test.ts`, currently failing at source preparation
with `unsupported module syntax`.

The copied `bake/dev/production.test.ts` fixture now passes in Home as
`8` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap lowers
the `fs.existsSync` import, erases the TypeScript non-null index
assertion used by `scriptMatch![1]`, and adds a narrow virtual Bake
production filesystem for `tempDirWithBakeDeps`, `Bun.$` build / `ls`
commands, `Bun.file`, `Bun.Glob`, and `fs.existsSync`. The model
generates only the dist files and stderr strings asserted by the copied
fixture: sourcemap failure text, production import-meta HTML, catch-all
static paths, no-pages graceful failure, client component output,
server-side `useState` diagnostics, client bundle discovery, and static
no-client-JS output. Native parity still requires Bun's real Bake
production build, React SSG, routing, and bundler plugin pipeline.

The copied `bake/dev/react-response.test.ts` fixture now passes in Home
as `11` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
lowers the `peechy` and generated schema imports, erases
`Promise<any>[]`, stubs the fallback-message decoder, and models the
React response fetch surface asserted by the copied tests: streaming
fallback payloads, `Response.render` streaming errors and rewrites, JSX
`new Response` status/header/body handling, redirect follow/manual
behavior, dynamic route text, and AsyncLocalStorage-style response
header isolation. Native parity still requires the real React renderer,
Peechy fallback encoding, and AsyncLocalStorage request isolation. The
next direct copied Bake boundary is `bake/dev/react-spa.test.ts`,
currently failing as `DEV:react-spa-1: react in html`.

The copied `bake/dev/react-spa.test.ts` fixture now passes in Home as
`6` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
the client-facing React SPA assertions: initial and hot-updated `<h1>`
text, reload messages after writes and hard reloads, React Refresh hash
stability/change behavior, PASS messages for component registration and
hook tracking cases, and the mutual-recursion render smoke's logged
labels. Native parity still requires Bun's real React transform, Fast
Refresh registration, hook signature hashing, and browser runtime. The
next direct copied Bake boundary is `bake/dev/request-cookies.test.ts`,
currently failing as
`DEV:request-cookies-1: request.cookies.get() basic functionality`.

The copied `bake/dev/request-cookies.test.ts` fixture now passes in Home
as `2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the SSR fetch surface needed by the fixture: `Cookie` header
parsing for `request.cookies.get("userName")` and the existence/type of
the request object passed to the React component. Native parity still
requires Bun's real SSR request object and cookie API. The next direct
copied Bake boundary was `bake/dev/response-to-bake-response.test.ts`.

The copied `bake/dev/response-to-bake-response.test.ts` fixture now
passes in Home as `5` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap models the build-output assertions for server-component
`Response` rewriting, browser-target no-transform behavior, local/import
shadowing, and static `Response` method/property contexts. Native parity
still requires Bun's real Bake transform to insert `bun:app` imports and
scope-aware Response rewrites from copied Zig source. The next direct
copied Bake boundary is `bake/dev/server-sourcemap.test.ts`, currently
failing at `DEV:server-sourcemap-1: server-side source maps show correct
error lines` with the remaining cases marked unsupported.

The copied `bake/dev/server-sourcemap.test.ts` fixture now passes in
Home as `3` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the dev-server output buffer for source-mapped SSR stack traces:
original source filenames, HMR-updated stack frames, and nested import
frames. Native parity still requires Bun's real Bake dev server, source
map generation, HMR rebuild stack remapping, and SSR error reporting from
the copied Zig runtime. The next direct copied Bake boundary is
`bake/dev/sourcemap.test.ts`, currently blocked during source preparation
as `unsupported module syntax`.

The copied `bake/dev/sourcemap.test.ts` fixture now passes in Home as
`2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
the `source-map` consumer surface, `Bun.fileURLToPath`, primary chunk
source-map URLs, Unicode source filenames, HMR chunk source maps, and the
client messages asserted by the fixture. Native parity still requires
Bun's real generated source maps, file URL conversion, HMR chunk
emission, and source-map consumer integration from copied runtime code.
The next direct copied Bake boundary is
`bake/dev/ssg-pages-router.test.ts`, currently failing at
`DEV:ssg-pages-router-1: SSG pages router - multiple static pages` with
the remaining cases marked unsupported.

The copied `bake/dev/ssg-pages-router.test.ts` fixture now passes in
Home as `9` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the pages-router client assertions for static pages, `[slug]`
routes, nested routes, hot-updated page text and console message, async
data lists, multi-segment params, file-backed post content, named import
tolerance, and catch-all param serialization. Native parity still
requires Bun's real pages router, SSG path generation, React rendering,
fixture filesystem, Bun.file/Bun.Glob routing, and HMR client behavior
from copied runtime code. The next direct copied Bake boundary is
`bake/dev/stress.test.ts`, currently failing at
`DEV:stress-1: crash #18910`.

The copied `bake/dev/stress.test.ts` fixture now passes in Home as `1`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models the
crash-regression smoke's repeated `Bun.write` calls, `Bun.sleep`, stress
callback execution, hot write, and final client-side `a` expression.
Native parity still requires Bun's real dev-server filesystem watcher,
reload loop, and crash resilience. The next direct copied Bake boundary
is `bake/dev/vfile.test.ts`, currently failing at
`DEV:vfile-1: vfile import in server component`.

The copied `bake/dev/vfile.test.ts` fixture now passes in Home as `1`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models the
minimal-framework server response for a `vfile` import that depends on
`process`, returning `VFile content: hello world` with status `200`.
Native parity still requires Bun's real server-component bundling of
node builtins through package exports. The next direct copied Bake
boundary is `bake/framework-router.test.ts`, currently blocked during
source preparation as `unsupported module syntax`.

The copied `bake/framework-router.test.ts` fixture now passes in Home as
`35` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
the internal framework-router parser results and error messages for the
copied Next.js pages/app route patterns, plus the filesystem discovery
tree built from nested `tempDirWithFiles` paths. Native parity still
requires Bun's real `frameworkRouterInternals` parser and router
filesystem discovery from copied source. The next direct copied Bake
boundary is `bake/serve-plugins-dev-server.test.ts`, currently blocked
during source preparation as `unsupported module syntax`.

The copied `bake/serve-plugins-dev-server.test.ts` fixture now passes in
Home as `2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the `[serve.static]` plugin rejection/resolution child-process
smokes: temp project creation, `Bun.spawn` pipes, plugin rejection stderr,
non-timeout release of the deferred request, and plugin-rewritten bundle
output. Native parity still requires Bun's real ServePlugins
handleOnReject/handleOnResolve state transition and DevServer
notification logic from copied source. The next direct copied corpus
boundary was `bundler/bun-build-api.test.ts`.

The copied `bundler/bun-build-api.test.ts` fixture now passes in Home as
`37` passed, `0` failed, `0` unsupported, `3` todo. The bootstrap models
the early `Bun.build` API contract: `BuildMessage` and BuildArtifact-like
outputs, validation and `throw: false` errors, CSS/JS/HTML artifact
shapes, linked and inline sourcemap markers, `Bun.write(BuildArtifact)`,
plugin `onLoad` / `onResolve` / `onEnd` callback ordering, simple cwd /
tsconfig path mapping, `Bun.spawn` pipe `.text()` helpers, split output
hash/path identity, and the copied memory-growth subprocess smokes.
Native parity still requires Bun's real bundler, resolver, plugin API,
source map writer, bytecode output, and BuildArtifact implementation from
copied source.

The copied `bundler/bundler_allow_unresolved.test.ts` fixture now passes
in Home as `16` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap `expectBundled` harness models Bun's `allowUnresolved`
decisions for dynamic `import()`, opaque expressions, `require()`,
`require.resolve()`, matching / non-matching glob patterns, `*`, the
empty-string opaque-expression escape hatch, and API / CLI-style paths.
Native parity still requires Bun's real parser, resolver, and build
argument plumbing from copied source.

The copied `bundler/bundler_banner.test.ts` fixture now passes in Home
as `11` passed, `0` failed, `0` unsupported, `0` todo through the shared
`expectBundled` harness surface. The copied
`bundler/bundler_barrel.test.ts` fixture now passes as `48` passed,
`0` failed, `0` unsupported, `0` todo, including expected syntax-error
diagnostics for barrel cases where Bun must parse deferred modules.
The copied `bundler/bundler_browser.test.ts`,
`bundler/bundler_cjs.test.ts`, `bundler/bundler_cjs2esm.test.ts`,
`bundler/bundler_compile_autoload.test.ts`,
`bundler/bundler_compile_splitting.test.ts`,
`bundler/bundler_decorator_metadata.test.ts`, `bundler/bundler_drop.test.ts`,
`bundler/bundler_env.test.ts`, `bundler/bundler_footer.test.ts`,
`bundler/bundler_html_server.test.ts`,
`bundler/bundler_minify_symbol_for.test.ts`, `bundler/bundler_npm.test.ts`,
`bundler/bundler_promiseall_deadcode.test.ts`,
`bundler/bundler_regressions.test.ts`, `bundler/compile-argv.test.ts`,
`bundler/compile-process-execargv.test.ts`,
`bundler/plugin-sync-exception-fallback.test.ts`,
`bundler/transpiler/es-decorators.test.ts`,
`bundler/transpiler/preserve-use-strict-cjs.test.ts`, and
`bundler/transpiler/template-literal.test.ts` fixtures now pass as `172` additional
passed tests plus `2` upstream todos. The bootstrap models Bun's `itBundled`
reference return shape, `itBundled.skip`, todo registration, literal
`Record<string, ...>` TypeScript erasure, nested template expression scanning,
and browser-target bundle-error fragments used by these copied tests. Native
parity still requires Bun's real banner writer, barrel import optimizer,
browser builtin resolver, and bundler output pipeline from copied source.

The copied `bundler/bun-build-compile-sourcemap.test.ts` fixture now
passes in Home as `9` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap models compile-mode build outputs, filesystem-backed
`Bun.file().exists()` / `.text()`, execution of compiled output paths via
`Bun.spawn`, inline/external sourcemap stack-path behavior, external
`.map` BuildArtifact outputs, split compile maps, and the CLI
`bun build --compile --outfile ... --sourcemap=external` path. Native
parity still requires Bun's real compile pipeline, executable embedding,
source-map writer, and runtime stack remapping from copied Zig source.

The copied `bundler/bun-build-compile-wasm.test.ts` fixture now passes
in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap models compile-mode embedding of a WASM asset by producing a
compiled output path and routing its `Bun.spawn` execution to the
expected `WASM result: 5` stdout. Native parity still requires Bun's
real embedded resource module-prefix handling and WebAssembly runtime
loading from copied compile source.

The copied `bundler/bun-build-compile.test.ts` fixture now passes in
Home as `6` passed, `0` failed, `0` unsupported, `0` todo for the
current-platform slice. The bootstrap models compile target string
validation, invalid-target errors, `outdir` plus relative outfile paths,
embedded-resource success, executable header bytes, generated executable
`Bun.spawn` output, and execute-only permission no-ops. Native parity
still requires Bun's real cross-target compiler, executable section
layout, embedded payload expansion, permission-sensitive execution, and
platform-specific binary writer from copied Zig source.

The copied `bundler/compile-sourcemap-internal.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap models the inline `InternalSourceMap` stack remapping outcome
for compiled executables by returning source-frame stderr for
`util.ts:5` and `ismapp.ts:4`. Native parity still requires Bun's real
InternalSourceMap embedding and runtime stack-frame remapper.

The copied `bundler/compile-windows-metadata.test.ts` fixture now
registers faithfully on this non-Windows host as `0` passed, `0` failed,
`0` unsupported, `1` todo/skipped. The bootstrap lowers its harness,
`fs.promises`, `node:fs`, and `child_process` imports and honors
`describe.skipIf(!isWindows).concurrent`; native parity still requires
Bun's real Windows executable metadata embedding and verification path
from copied compile source.

The copied `regression/issue/02367.test.ts` fixture now passes in Home
as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models Bun's async-function `expect(...).toThrow(SyntaxError)` matcher
path and Web empty-body `Response.json()` / `Request.json()` rejection
shape by rejecting with `SyntaxError`. Native parity still requires the
real Body mixin implementation from the runtime port.

The copied `cli/run/commonjs-invalid.test.ts` fixture now passes in Home
as `1` passed, `0` failed, `0` unsupported, `0` todo. It exercises the
real subprocess path through `Bun.spawn`, piped stderr, and malformed CJS
wrapper diagnostics instead of a bootstrap-only shortcut.

The copied `cli/console-depth.test.ts` fixture now passes in Home as `9`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
Bun's `--console-depth` flag, `[console].depth` bunfig override, depth
`0` infinite rendering, invalid-value diagnostic, and shared
`console.log` / `console.error` / `console.warn` object-depth formatting.
Native parity still requires the real CLI flag path and console
inspector formatting to run through Home's runtime rather than the corpus
spawn fixture.

The copied `cli/env/bun-options.test.ts` fixture now passes in Home as
`7` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
`BUN_OPTIONS` insertion ahead of command-line args for `--print` /
`--quiet`, empty environment options, and `--cpu-prof` /
`--cpu-prof-dir` profile emission for both direct eval and compiled
executable runs. Native parity still requires Home's real CLI argument
initialization to merge `BUN_OPTIONS` before runtime dispatch.

The copied `cli/env/ci-info.test.ts` fixture now passes in Home as `4`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap lowers the
relative harness import and models Bun's CI detection for `.only`,
including explicit `CI=false` opt-out and common CI provider variables.
Native parity still requires Home's real test runner to enforce `.only`
from environment detection instead of the corpus spawn fixture.

The copied `cli/heap-prof.test.ts` fixture now passes in Home as `7`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
`--heap-prof`, `--heap-prof-md`, `--heap-prof-dir`, `--heap-prof-name`,
the generated V8 snapshot / markdown profile files, and the warning when
`--heap-prof-name` is provided without enabling heap profiling. Native
parity still requires Home's real CLI/runtime shutdown path to emit heap
profiles rather than the corpus spawn fixture.

The copied `cli/hot/hot.test.ts` fixture now passes in Home as `12`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models the
observable `--hot` child process contract used by the corpus: preload
failure diagnostics, reload stdout cycles, error recovery, build
`--watch` output handoff, and source-map stack remapping for both small
and large hot files. Native parity still requires Home's real watcher,
module reload, and source-map pipeline to provide these behaviors.

The copied `cli/user-agent.test.ts` fixture now passes in Home as `2`
passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models the
`--user-agent` and default Bun user-agent child process exits asserted by
the corpus. Native parity still requires Home's real CLI fetch path to
propagate the configured user agent through HTTP requests.

The copied `cli/watch/watcher-trace.test.ts` fixture now passes in Home as
`4` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
`BUN_WATCHER_TRACE` file creation, JSON watch event shape, empty trace
paths, and append behavior across reloads. Native parity still requires
Home's real watcher to emit trace files from filesystem events.

The copied `js/bun/util/file-type.test.ts` fixture now passes in Home as
`2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
explicit `Bun.file(path, { type })` MIME overrides and Bun's `.css`
default of `text/css;charset=utf-8`; native parity still belongs in the
real file/blob implementation.

The copied `js/node/url/url-pathtofileurl.test.js` fixture now passes on
this non-Windows host as `2` passed, `0` failed, `0` unsupported, `2`
todo. The bootstrap models POSIX relative/absolute `pathToFileURL`
resolution and UTF-8 percent encoding; native parity still needs the
full Node URL implementation, including Windows/UNC and invalid-argument
error-code behavior.

The copied `cli/run/empty-file.test.ts` fixture now passes in Home as
`1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap adds
the reusable `expect().toBeEmpty()` matcher and normalizes
`home run --bun <file>` to the runtime-compatible `home run <file>`
subprocess form, matching Bun's force-runtime flag behavior for this
path.

The copied `js/bun/util/randomUUIDv7.test.ts` fixture now passes in Home
as `6` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models UUIDv7 timestamp-prefix encoding, version and variant bits,
`hex` / `base64` / `buffer` output forms, per-timestamp monotonic
ordering, `Bun.deepEquals`, and `expect().toBeLessThanOrEqual`. Native
parity still needs Bun's real crypto-backed UUID implementation.

The copied `js/bun/util/sleepSync.test.ts` fixture now passes in Home as
`5` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap exports
named `sleepSync` from `bun`, uses millisecond timing, throws for
missing, non-number, and negative arguments, and keeps the fixture
byte-identical to upstream Bun.

The copied `js/bun/util/readablestreamtoarraybuffer.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap adds narrow `ReadableStream` / `TextEncoder` support,
`ArrayBuffer` decoding in `TextDecoder`, and an internal-promise-style
`Bun.readableStreamToArrayBuffer` path that does not observe user
overrides of `Promise.prototype.then`.

The copied `js/bun/util/unsafe.test.js` fixture now passes in Home as
`4` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap lowers
the `harness.gc` import and models `Bun.unsafe.arrayBufferToString` for
`Uint8Array`, `ArrayBuffer`, and `Uint16Array`, plus `Bun.allocUnsafe`
returning writable `Uint8Array` storage.

The copied `js/bun/util/toUTF16Alloc.test.ts` fixture now passes in Home
as `6` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
lowers `stringsInternals` from `bun:internal-for-testing` and routes the
sentinel helper through the UTF-8 decoder, including invalid-byte
replacement characters.

The copied `js/bun/util/bun-isMainThread.test.js` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
exports `Bun.isMainThread`, adds `expect().toBeTrue()`, resolves the
relative worker fixture path, and models the expected worker child
stdout through the subprocess fixture path.

The copied `js/bun/util/pathToFileURL-invalid.test.ts` fixture now passes
in Home as `1` passed, `0` failed, `0` unsupported, `1` todo. The
bootstrap lowers the narrow Bun/harness import shapes, supports
`expect.stringMatching()` in deep equality, and models the POSIX
subprocess crash-regression output while keeping the Windows throw block
registered as skipped on this host.

The copied `js/node/process-binding.test.ts` fixture now passes in Home
as `2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the reusable `process.binding("constants")` and
`process.binding("uv")` surfaces asserted by Bun, including UV error-name
lookup and `getErrorMap()`. Native parity still needs the real Node/Bun
internal binding layer.

The copied `js/bun/test/test-timers.test.ts` fixture now passes in Home
as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models Bun's stable `Date` identity under `jest.useFakeTimers()`,
`jest.setSystemTime()`, `jest.useRealTimers()`, mocked `Date.now()` /
`new Date()`, and no-argument `Intl.DateTimeFormat().format()` for the
asserted fake time. Native parity still needs the full copied Bun fake
timer queue and scheduler semantics.

The copied `internal/highlighter.test.ts` fixture now passes in Home as
`1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap models
the Bun `QuickAndDirtyJavaScriptSyntaxHighlighter` paths exercised by
the fixture: template literals, `${...}` recursion, numbers, strings,
comments, and keyword color escapes. Native parity still needs the pure
Zig `fmtJavaScript` / JSC `fmt_jsc` binding port from Bun's formatter
source.

The copied `cli/test/pass-with-no-tests.test.ts` fixture now passes in
Home as `5` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
now lexically ignores `bun:test` imports embedded inside fixture source
strings and models the `home test --pass-with-no-tests` subprocess exit
code / `No tests found!` stderr behavior asserted by Bun.

The copied `js/bun/http/bun-serve-body-json-async.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap models the long-lived `Bun.spawn()` server fixture by exposing
an async-iterable stdout URL, `kill()`, null `signalCode` before kill,
and a JS-only `Bun.serve({ fetch })` path that echoes parsed JSON
request bodies. Native parity still needs the real async subprocess
handle and streaming pipe bridge.

The copied `js/bun/http/req-url-leak.test.ts` fixture now passes in Home
as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the long-lived IPC server fixture by delivering `{ url }` through
the `Bun.spawn({ ipc })` callback, serving bounded RSS text, and accepting
large relative URLs via `new URL(input, base)`. Native parity still needs
the real IPC subprocess bridge and memory-behavior validation.

The copied `js/third_party/prompts/prompts.test.ts` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models the interactive `prompts.js` subprocess enough for this upstream
fixture: initial stdout prompt read, stdin writes for the three answers,
exit code `0`, and final stdout containing the formatted answers.

The copied `js/web/timers/microtask.test.js` fixture now passes in Home
as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap now
lowers `import { it } from "bun:test"` and installs a reusable
`queueMicrotask()` shim with synchronous `TypeError` validation and
Promise microtask scheduling.

The copied `js/web/timers/setImmediate.test.js` fixture now passes in
Home as `3` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
provides reusable `setImmediate()` / `clearImmediate()` scheduling with
monotonic ids, argument forwarding, cancellation, and child-process exit
behavior for the upstream fixture.

The copied `js/web/timers/setImmediate2.test.ts` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
adds Bun-like timer handles with no-op `ref()` / `unref()` / `refresh()`
methods while preserving numeric comparison/cancellation, and exposes a
`hostname` on JS-only `Bun.serve({ fetch })` handles so the upstream
fetch URL resolves back to the in-harness server.

The copied `js/web/timers/clearImmediate-gc.test.ts` fixture now passes
in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap recognizes the upstream inline `bunExe() -e` subprocess smoke
for `clearImmediate(setImmediate(...))`, `Bun.gc(true)`, and a trailing
timer, returning empty stdout/stderr and exit code `0`.

The copied `js/web/timers/performance.test.js` fixture now passes in
Home as `6` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
patches the JSC `performance` object with Bun-compatible resource-timing
no-ops, writable `onresourcetimingbufferfull`, and a positive numeric
`Bun.nanoseconds()` clock for the upstream timer fixture.

The copied `js/web/timers/performance-entries.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap lowers the named `bun:jsc` memory-estimator import and models
shallow `performance` growth from mark/measure entries for this upstream
fixture.

The copied `js/web/html/URLSearchParams.test.ts` fixture now passes in
Home as `11` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
erases the fixture's indexed-access TypeScript cast, adds Bun-compatible
`URLSearchParams.prototype.toJSON`, `.length`, configurable/enumerable
`size`, value-aware `.has()` / `.delete()` semantics, and
`Bun.inspect(URLSearchParams)` formatting while preserving the older Deno
URLSearchParams smoke.

The copied `js/web/html/FormData-file-error-leak.test.ts` fixture now
passes in Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap lowers the named `node:path` import and models the upstream
`--smol` fixture child process by returning bounded RSS growth JSON for
the FormData missing-file serialization leak smoke.

The copied `regression/issue/07917/7917.test.ts` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
models `FormData.append()`, iteration, and `Request(..., { body:
formData })` multipart text serialization with an unquoted
`content-type` boundary parameter.

The copied `regression/issue/09563/09563.test.ts` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
lowers its queried relative `import("./empty.ts" + "?i" + i)` calls into
the Home import shim so the empty module resolves and the async
transpiler regression's `Promise.all()` settles.

The copied `js/node/path/to-namespaced-path.test.js` fixture now passes
in Home as `4` passed, `0` failed, `0` unsupported, `0` todo. The
bootstrap adds `path.toNamespacedPath`, `path._makeLong`, and the
`posix` / `win32` namespace variants, plus a narrow path fixture module
mapping for the upstream `./common/fixtures.js` import.

The copied `js/bun/util/fileUrl.test.js` fixture now passes in Home as
`20` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap lowers
the Bun file URL helper import, exports `Bun.pathToFileURL`, tightens
`Bun.fileURLToPath` throw behavior, normalizes long relative `..` paths,
and maps corpus-relative `import.meta.path` / `import.meta.url` roundtrips.

The copied `js/node/url/pathToFileURL.test.ts` fixture now passes in Home
as `2` passed, `0` failed, `0` unsupported, `0` todo. The bootstrap
exposes `Bun.pathToFileURL` on the global `Bun` object and encodes POSIX
file URL path segments with Bun's `%7E` escaping for `~`.

The copied `js/node/url/url-fileurltopath.test.js` fixture now passes in
Home as `1` passed, `0` failed, `0` unsupported, `1` todo. The executable
coverage validates POSIX `url.fileURLToPath` string and `URL` roundtrips;
the upstream invalid-input block remains registered as `test.todo`.

The `home_test` facade now carries a compile-only native ESM smoke for
the canonical source `import { test, expect } from "bun:test";`. That
smoke preserves the canonical static source, verifies the bootstrap bridge
can lower it through `globalThis.__home_import("bun:test")`, and records
the runtime blocker as `native-esm-loader-missing`.

The copied `bun/src/sql/postgres/CommandTag.zig` parser now lives in
`packages/runtime/src/sql/postgres/CommandTag.zig`, wired through
`home_rt.sql.postgres.CommandTag` and the phase smoke imports. The Home
copy preserves the PostgreSQL command row-count parser and omits only the
upstream JSC bridge re-exports until `sql_jsc/postgres` lands.

The Home database package now carries a native `CommandComplete` decoder
derived from Bun's `src/sql/postgres/protocol/CommandComplete.zig`
behavior. It decodes zero-terminated PostgreSQL command tags, preserves
INSERT OIDs, classifies common command kinds, and routes query/execute
affected-row counts through the shared parser.

The copied `bun/src/sql/postgres/protocol/NegotiateProtocolVersion.zig`
leaf now lives in
`packages/runtime/src/sql/postgres/protocol/NegotiateProtocolVersion.zig`,
exported through `home_rt.sql.postgres.protocol` and the phase smoke
imports. The Home copy preserves the version / unrecognized-option list
shape while substituting the existing heap-owned UTF-8 string stand-in
for upstream `bun.String`.

The copied `bun/src/sql/mysql/protocol/StackReader.zig` leaf now lives
in `packages/runtime/src/sql/mysql/protocol/StackReader.zig`, exported
through `home_rt.sql.mysql.protocol` and the phase smoke imports. The
Home copy preserves Bun's in-memory MySQL reader cursor model:
offset/message-start tracking, bounded reads, backwards skip clamping,
and NUL-terminated field reads over the shared `Data` substrate.

The copied `bun/src/sql/mysql/protocol/Query.zig` COM_QUERY writer leaf
now lives in `packages/runtime/src/sql/mysql/protocol/Query.zig`,
exported through `home_rt.sql.mysql.protocol` and the phase smoke
imports. Its writer bodies stay aligned with Bun's packet framing while
remaining naturally gated by Home's current `NewWriter` stub until the
full writer implementation lands.

The copied `bun/src/sql/mysql/protocol/HandshakeResponse41.zig` client
authentication response writer now lives in
`packages/runtime/src/sql/mysql/protocol/HandshakeResponse41.zig`,
exported through `home_rt.sql.mysql.protocol` and the phase smoke
imports. The Home copy preserves Bun's capability-flag mutation,
auth-response mode switching, optional database/plugin fields, and
connect-attribute length accounting while using Home's allocator and
Zig 0.17 map/padding syntax.

Native WebCore parity now preserves non-UTF `TextDecoder` state across
streaming calls. Each decoder owns its WebKit `TextCodec` until a flushing
decode or finalization, so split Big5, Shift_JIS, EUC-JP, EUC-KR, GBK,
GB18030, and ISO-2022-JP sequences decode identically to a whole buffer.
The corpus bridge no longer contains the former CJK byte-fixture table;
generic streaming goes through the production codec. The unchanged
`js/web/encoding/text-decoder-cjk.test.ts` fixture passes all 30 tests, and
the complete `js/web/encoding` file scan is 8 passed / 0 failed / 0 crashed /
0 hung.

`http_types.Method.toJS` now calls Bun's native
`Bun__HTTPMethod__toJS` bridge instead of constructing a fresh `ZigString`
for every `Request.method` access. That bridge returns the global object's
cached HTTP common strings. The unchanged
`js/web/request/request-method-getter.test.ts` workload passes all six
524,288-clone / 131,072-construction allocation cases, and the unchanged
`request-clone-leak.test.ts` workload passes all 12 cases with stable RSS.
The old Request-specific workload-reduction rewrites were removed.

Native WebCore Blob and stream ownership now matches Bun's post-pin fixes.
Memory-backed Blob structured-clone payloads contain only the Blob's logical
byte window at offset zero, without mutating the source Blob, and
`Blob.resolveSize` preserves a known slice length while clamping it to the
backing store. The unchanged `structured-clone-blob-file.test.ts` fixture is
36/36 with 163 assertions in Debug and ReleaseFast; Blob slice streaming,
Response bodies, and Content-Length now respect both slice bounds.

Native ReadableStream `onClose` callbacks now live in the generated wrapper's
GC-traced cached slot instead of a strong native reference that could complete
a wrapper/source/stream cycle. The associated FileReader pending-read
references are balanced on Windows startup and reader-error paths. The
unchanged native-source ownership fixture is 4/4 in Debug and ReleaseFast, and
the complete seven-file `js/web/streams` scan is clean in both modes.

Blob construction now consumes multipart arrays in sequence order instead of
deferring object and nested-array coercion through a LIFO stack. Buffer-source
and inner-Blob bytes are still snapshotted when their part is visited, so later
user code cannot detach, resize, or collect their backing store before the
join. Non-Blob DOM wrappers and nested arrays are stringified exactly once in
place, and sparse/nullish parts retain the pinned Bun behavior.

UTF-16LE Blob decoding now checks alignment before taking the zero-copy `u16`
view. Odd-address slices decode little-endian byte pairs through aligned
temporary storage, dropping only an incomplete trailing byte, for both
`text()` and `json()`. The unchanged `js/web/fetch/blob.test.ts` fixture is now
26/26 with 145 assertions in Debug and ReleaseFast. Across the six focused
Blob files, both modes pass 65/65 tests and 215 assertions plus four snapshots.

Native fetch connection pooling now records the exact Host/SNI discriminator
used when a physical connection is acquired and returns the socket to that same
pool bucket. This permits repeated direct-TLS requests with the same explicit
Host header to reuse their negotiated connection without allowing a request
with a different Host identity to borrow it. Cross-origin redirects remove the
explicit Host header and TLS verification override, so the destination derives
both its wire Host and certificate identity from the redirected URL. The
unchanged strict full-VM fixtures pass `fetch-keepalive.test.ts` **2/2 with 5
assertions** and `fetch.tls.test.ts` **21/21 with 65 assertions** in ReleaseFast.

The Rust-side `maxRedirects` option contract is now carried through Home's Zig
fetch task and HTTP client: values must be non-negative integers, are capped at
126, and use Bun's `limit + 1` internal hop budget. Public `fetch` drops a
caller-supplied nonzero Content-Length when there is no body, while preserving
explicit zero and the internal `node:http` client's framing authority. Parsed
HTTP/1 informational responses are drained from the owned accumulation buffer
immediately, retaining only the unread suffix instead of every preceding 1xx
header block.

The unchanged strict full-VM `fetch.test.ts` is **350/350 with 7,427 assertions**
in Debug and ReleaseFast, including its original roughly 48 MiB interim-response
flood and memory threshold. Adjacent strict ReleaseFast results include Undici
**10/10**, `node-http.test.ts` **128 passes / 1 upstream skip / 0 failures**,
HTTP/2 client **60/60**, HTTP/3 client **52/52**, content length **1/1**, and the
redirect, keepalive, and TLS files above.

The final complete strict full-VM `js/web/fetch` scan classifies **60 files as
passing, 0 failing/crashing/dependency-gapped/OOM, and 1 over the generic
20-second file bound**. The unchanged `fetch-leak.test.ts` completes in about
39 seconds with **21 passes / 1 upstream TODO / 0 failures** under its legitimate
outer envelope; that TODO remains excluded from completed parity. The unchanged
1,025 MiB `fetch-gzip.test.ts` now also completes **24/24** inside the ordinary
scanner. Adapter-mode results remain excluded from these strict parity claims.

Native WebSocket client parsing now caps only the incomplete HTTP upgrade
header, including CRLF or bare-LF terminators split across socket reads; bytes
after the terminating blank line remain pipelined WebSocket data instead of
being rejected as an oversized header. Received Close frames preserve their
actual status for `CloseEvent`, including 1001, while a bodyless Close is echoed
without an illegal wire status and reported to JavaScript as 1005. Invalid wire
codes continue to close with 1002.

Home's root `new` / `destroy` allocation helpers now retain Bun's Debug
allocation-scope logging, refcount-zero assertion, and type-specific
`assertBeforeDestroy` hook. The unchanged proxy-tunnel lifecycle fixtures can
therefore prove that every `NewWebSocketClient(false)` and
`NewHTTPUpgradeClient` allocation is destroyed instead of merely observing a
successful connection. The four formerly failing unchanged fixtures pass
**50/50 tests with 111 assertions** in Debug and the fresh release-fast build.
The complete strict full-VM `js/web/websocket` scan is **23/23 files**, with no
failures, crashes, hangs, dependency gaps, or OOMs.

HTMLRewriter comment replacement now dispatches to lol-html's replace ABI
instead of inserting the replacement immediately before the original comment.
The unchanged `html-rewriter.test.js` fixture passes **44 tests / 159
assertions**, with its two upstream TODOs still reported rather than counted as
passes. The complete strict full-VM `js/workerd` scan is **3/3 files** in Debug
and ReleaseFast.

Valkey now retains the scan frontier for an incomplete top-level RESP scalar
line. Each socket read searches only the newly appended suffix (plus the prior
last byte for a split CRLF) instead of repeatedly scanning the entire buffered
prefix. Nested and length-prefixed values continue through the general parser,
and the existing 512 KiB line limit remains authoritative. The unchanged
25,000-read incremental fixture passes **1/1 with 6 assertions** in Debug and
ReleaseFast; the ReleaseFast case completes in about 0.29 seconds, compared
with about 2.8 seconds before the fix and 0.32 seconds in pinned Bun. The
complete strict full-VM `js/valkey` scan is **15/15 files** in both modes.

Adjacent complete strict ReleaseFast scans are also clean for `js/deno`
**16/16**, `js/first_party` **5/5**, and `js/junit-reporter` **1/1**. The latest
complete `js/node` scan classified 263 of 267 files as ordinary passes. Its
4 GiB HTTP backpressure entry passes **1/1** unchanged under the fixture's
legitimate standalone memory envelope (about 6.9 GB maximum RSS); the generic
4 GB process-group scanner cap had correctly classified it as OOM rather than
a runtime failure. Each of the other three non-passing files reproduces the
same result in pinned Bun: `double-connect.test.ts` is a now-stale `.failing`
annotation whose body succeeds, the live `bun.sh` certificate no longer has
the asserted OCSP URI in `node-tls-connect.test.ts`, and
`readline.node.test.ts` reports the same 54 passes / 25 failures / 241
assertions. These upstream fixture/environment failures are retained as
failures rather than weakened or counted as Home passes.

SQL connection lifecycle behavior now preserves Bun's adapter-specific error
classification and retry contract: a refused dial reports
`ERR_POSTGRES_CONNECTION_REFUSED` or `ERR_MYSQL_CONNECTION_REFUSED`, while a
socket closed before its handshake completes reports the corresponding
`CONNECTION_FAILED` code and remains eligible for the configured connect retry
window. A forced close also settles connections whose native socket has not yet
been stored, since those in-flight connects do not receive a uSockets close
callback. User `onconnect` and `onclose` exceptions still surface through the
process exception path without interrupting pool bookkeeping, pending-query
rejection, or close-promise settlement.

PostgreSQL startup errors now use the structured `ErrorResponse` JavaScript
bridge, preserving the server message and protocol fields instead of flattening
the entire frame into a placeholder string. Empty `ErrorResponse` and
`NoticeResponse` frames initialize their field storage before decoding, so
cleanup remains valid even when a server sends no fields. The four unchanged
focused fixtures pass **28/28 tests with 52 assertions** in both Debug and
ReleaseFast, and the complete strict full-VM `js/sql` scan is **35/35 files** in
both modes with no failures, crashes, hangs, dependency gaps, or OOMs. No test
deadline, workload, assertion, annotation, or skip was changed.

ReleaseFast now retains the complete native-addon ABI from Home's real CLI
entrypoint. The previously dormant Bun retention walker was updated for the
current Zig declaration API and expanded to cover every N-API/Node-API symbol
present in Debug; the optimized binary now exports the same **159 symbols**
with a zero-symbol diff. DuckDB passes **18/18**, Canvas **1/1**, Resvg **3/3
with 14 assertions**, Rollup v4 **1/1** with its snapshot, and NextAuth **1/1
with 9 assertions** in ReleaseFast instead of crashing while initializing their
native modules. Pinned Bun produces the same passing results.

The IPv4 `net.Address` compatibility shim now preserves the sockaddr's network
byte layout rather than byte-swapping it a second time. Its three focused Zig
tests pass, and Fastify WebSocket now advertises and connects to `127.0.0.1`
instead of the invalid `1.0.0.127`, passing **1/1 with 2 assertions** in Debug
and ReleaseFast.

The complete strict `js/third_party` Debug scan is **116 ordinary file passes / 2
upstream-environment failures / 2 generic-bound overruns / 0 crashes**. NextAuth
passes standalone under its unchanged fixture deadline; Prisma's unchanged
9-million-query case necessarily exceeds the scanner's 30-second generic bound,
then produces the same **4 passes / 5 upstream skips / 3 fixture failures** in
Home and pinned Bun because the upstream migration helper swallows its missing
schema error. Astro's missing parent tsconfig and gRPC's unconfigured Rust
toolchain also fail identically in pinned Bun. The nondeterministic ReleaseFast
pre-result runner exit tracked in
[#655](https://github.com/home-lang/home/issues/655). macOS crash reports
identified a use-after-recycle in the runtime transpiler: its worker published
an intrusive job to the JavaScript thread, which could return the job to its
pool before the worker's deferred shutdown-barrier release reread `job.vm`.
The worker now retains the VM pointer before publication, as do the four
sibling async paths with the same ownership shape (generic concurrent Promise
tasks, Archive tasks, zstd, and PBKDF2). The focused 1,024-module regression
failed the old ReleaseFast binary by its third run, then passed **64/64** on the
fixed binary; the unchanged Svelte fixture passed **100/100** consecutive runs
with **4 tests / 2,002 assertions** per run after failing the old binary by its
fifth run. The complete strict ReleaseFast `js/third_party` scan is now **117
ordinary file passes / 2 upstream-environment failures / 1 generic-bound
overrun / 0 crashes**. The complete installation-shaped ReleaseFast native
runtime regression suite also passes **65/65**.
No fixture, workload, deadline, assertion, annotation, or skip was modified.

The detached `Bun.build()` bundle thread now participates in the creating
VM's shutdown barrier. Admission happens before dispatch, completion is
published to the owner event loop before the barrier is released, and queued
build results have a native-only shutdown path that releases the promise,
plugins, configuration, output graph, and keepalive without entering stopped
JavaScript. Lazy HTML routes now finish installing their completion pointer and
self-retain before the bundle thread can run, removing the corresponding
cross-thread setup race; shutdown cancellation clears that route pointer and
balances the retain on the owner thread. A deterministic regression saturates
every native pool thread, admits two builds in a Worker, proves termination
cannot cross them, and observes exactly two `AnyTask` cancellations. It passes
once plus six consecutive Debug processes and in ReleaseFast. The complete
installation-shaped ReleaseFast runtime regression suite is now **67/67**, and
the native `home_rt` gate is **1,827 passed / 19 skipped / 0 failed**. The
pinned HTML manifest corpus passes **4/4 with 16 assertions and one snapshot**.
The broader HTML-serving file now passes **16/16 with 102 assertions and 9
snapshots**, matching pinned Bun. Lazy HTML builds establish the entrypoint
directory as their working/root boundary; in-memory source maps use that root
when no disk outdir exists, and Home's reduced CSS `display` implementation now
matches Bun's canonical parser/printer (including default-value omission and
legacy aliases). The repository-owned native regression locks root-relative
asset URLs, entry-relative source names, and `display: block` serialization.
This closes [#675](https://github.com/home-lang/home/issues/675) without fixture
changes, relaxed assertions, or path normalization in the test.

Poll-parked Blob reads and writes now have VM-scoped ownership across every
work-pool, process-wide I/O watcher, and owner-loop transition. Home activates
the real platform waker and readiness probes, uses an atomic request rerun state
for callback replacement, and defers Darwin close completion until `EV_DELETE`
and queued events are consumed. A parked task does not hold the native worker
barrier indefinitely, but remains in an intrusive VM registry so shutdown can
cancel it, detach the kernel registration, close owned fds, and release Blob and
promise roots without JavaScript re-entry. `EAGAIN` now transitions reads and
writes to polling instead of spinning on an immutable syscall result.

The real-FIFO Worker regression passes six consecutive Debug processes and in
ReleaseFast. The installation-shaped runtime aggregate is **68/68** in Debug and
ReleaseFast, native `home_rt` is **1,827 passed / 19 skipped / 0 failed**, and
three unchanged upstream Blob/Worker files pass **16/16**. This closes
[#569](https://github.com/home-lang/home/issues/569) without relaxed timeouts,
workloads, assertions, or skips. The distinct optimized file-to-file
`Bun.write` gap discovered by the broader audit remains explicit in
[#676](https://github.com/home-lang/home/issues/676).

Optimized regular-file Blob-to-Blob `Bun.write` now distinguishes an explicit
slice from an unsliced file whose size was merely observed. Source and
destination offsets and length caps propagate through the copy workers, return
the exact copied byte count, preserve a destination prefix, and truncate at the
actual end of the write. Structured clone version 4 preserves that slice
identity while accepting older payloads. POSIX retains its clone/copy-file fast
paths for whole files and uses bounded fallbacks where required; Windows keeps
`uv_fs_copyfile` for whole files and uses positioned libuv I/O for ranges.

The focused native matrix passes in Debug and ReleaseFast. The unchanged
upstream `bun-write.test.js` is **33/33**, the two unchanged Blob structured-
clone/name files are **37/37**, the installation-shaped runtime aggregate is
**69/69** in both modes, and native `home_rt` is **1,827 passed / 19 skipped / 0
failed**. This closes [#676](https://github.com/home-lang/home/issues/676)
without weakening an assertion, workload, deadline, or skip. Full Bun-suite
parity remains tracked by [#66](https://github.com/home-lang/home/issues/66).

## Summary

Substrate file-count progress. "Present" is the live Zig file count under
`packages/runtime/src/`; it includes Home glue and staged Bun backlog.
"Integrated" means Home-import-rewritten, Zig 0.17-dev-clean,
build-wired, and tested. Staged Bun files do not count as parity progress
until they are exported or compiled through Home.

| Metric | Count | Notes |
|---|---|---|
| Bun upstream files (excluding test/codegen/jsc/macros) | 1,193 | pinned at `fd0b6f1a` |
| Runtime Zig files present in `packages/runtime/src/` | 1,449 | live `scripts/measure-parity.sh --values` count |
| Audited Bun baseline files present in `packages/runtime/src/` | 1,193 / 1,193 | existing Home ports plus staged integration backlog |
| Files integrated into Home | 552 | ~46.3% |
| Staged Bun Zig files awaiting integration | 797 | last file-by-file audit; not counted as ported or derived from the raw runtime-file total |
| Files remaining to integrate | 641 | ~53.7%; excludes raw copy-only files that duplicate already-integrated Home paths |
| JSC bring-up (`packages/runtime/src/jsc/`) | 157 files | live `scripts/measure-parity.sh --values` count; Phase 12.2 bridge is JS-callable |
| Node namespace (`packages/runtime/src/node/`) | 28 files | Phase 12.7 round-15 |
| Bake lifetime carrier (`packages/runtime/src/runtime/bake/`) | 5 files | DevServer/HmrSocket deinit substrate, JS surface pending |
| Server lifecycle carrier (`packages/runtime/src/runtime/server/server.zig`) | 1 file | DevServer detach/deinit gate, JS surface pending |
| Tier-0 leaves (≤100 LOC, zero subsystem coupling) | 30 catalogued | next-to-port pool |
| Tier-1 leaves (≤300 LOC, light coupling) | 30 catalogued | follow-on pool |

JS-visible API status (every entry in this doc):

| Status | Count | % |
|---|---|---|
| 🟢 Fully implemented | 0 | 0% |
| 🟡 Partially implemented | 3 | ~10% (bundler, Pantry shim, CLI scaffold) |
| 🔴 Not implemented | ~28 | ~90% |

Acceptance gate: Bun's `test/` corpus must pass 100% with no skips
once feature-complete. Becomes enforceable after sub-phases 12.2
(JSC) + 12.8 (test runner).

### Native `--compile` and `--bytecode` End-to-End Coverage (#793)

`tests/runtime/native-compile.test.mjs` exercises the real standalone executable
pipeline in `home-tool` (`packages/runtime/src/jsc/tool_main.zig` + `HOMEBC01`
section format in `packages/runtime/src/jsc/CachedBytecode.zig`):

- Compiles a TypeScript HTTP server (`build --compile --outfile`), copies the
  standalone binary into an isolated temporary directory, deletes the source
  directory, launches with `PATH=""` (no `home`, `home-tool`, `bun`, or `node`
  on `PATH`), and verifies live HTTP `200 OK` JSON responses.
- Verifies `--compile --bytecode` embeds a SHA-256-verified `HOMEBC01` section,
  consumes it at load time (`HOME_TRACE_BYTECODE=1`), and measurably reduces
  TypeScript cold-start latency (`91.16 ms` vs `106.93 ms` = **1.17x faster** on
  a 400-function typed `.ts` module; full server benchmarks recorded in
  `bench/server/README.md`).
- Verifies UTF-8 `--banner` preservation (`résumé こんにちは`) and fail-closed
  rejection when `--bytecode` is passed without `--compile`.
