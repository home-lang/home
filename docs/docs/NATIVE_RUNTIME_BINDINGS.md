---
description: "Documentation of native C++ runtime binding ownership and reproducible macOS compiler-only build commands."
---

# Native runtime binding ownership

Home's JSC-enabled build still links most C++ bindings and vendor libraries from a configured local Bun build. A successful build is not evidence that every runtime component has been ported into Home.

`BunProcess.cpp` is now compiled from Home's source at `packages/runtime/upstream/src/jsc/bindings/BunProcess.cpp`. The corresponding external object is excluded from linking. This makes changes such as the corrected `process.config.variables.v8_enable_i18n_support` field effective in the main runtime, workers, and the native test runner.

## Build and dependencies

For compiler-only and freestanding kernel builds on macOS (without a local Bun native object tree), run:

```bash
./pantry/.bin/zig build home -Doptimize=ReleaseSafe -Denable_jsc=false
```

Omitting `-Denable_jsc` automatically disables the JSC/Bun native link when `.native/liblolhtml.a`, `HOME_BUN_WEBKIT_LIB`, or `HOME_BUN_OBJ_ROOT` is absent. Passing `-Denable_jsc=true` explicitly without those native prerequisites stops during configuration with the exact missing requirement instead of falling through to unresolved linker symbols.

Run `zig build debug -Denable_jsc=true` when the Bun native artifacts are present. The existing `HOME_BUN_OBJ_ROOT` and `HOME_BUN_WEBKIT_LIB` overrides still select the external native artifacts.

`zig build home -Denable_jsc=true` builds the complete Home executable and its `hm`/`homecheck` aliases. `zig build native-runtime-bindings -Denable_jsc=true` verifies and caches Home's owned C++ binding objects before building the complete executable. Both targets use the same object producers and ABI settings. Runtime verification uses the complete Home executable. `-Dstrip=true` strips symbols from compiler executables for a release build with less debug metadata; it preserves the runtime and compiler features.

For the Home-owned bindings, the build requires `compile_commands.json` next to the external `obj` directory and entries for `BunProcess.cpp`, `napi.cpp`, the registry's unified translation unit, `UnifiedSource-src_jsc_bindings-4.cpp` (ScriptExecutionContext), `UnifiedSource-src_jsc_bindings_webcore-0.cpp` (BroadcastChannel and its shared registry), `UnifiedSource-src_jsc_bindings_webcore-1.cpp` (JSAbortSignalCustom and JSBroadcastChannel), `UnifiedSource-src_jsc_bindings_webcore-3.cpp` (MessagePort, MessageEvent and JSWorker), `UnifiedSource-src_jsc_bindings_webcore-4.cpp` (MessagePortPipe), `UnifiedSource-src_jsc_bindings_webcore-5.cpp` (Worker), `UnifiedSource-src_jsc_bindings-0.cpp` (BunWorkerGlobalScope), and `UnifiedSource-src_jsc_bindings_webcore-2.cpp` (JSMessagePort and JSMessageEvent). It uses each entry's compiler, ABI flags, generated headers, and dependency include paths. Missing metadata is an error, not a fallback to stale external objects.

The source is copied into the build cache so quoted includes use the ABI-matched external headers. Saved precompiled headers are not reused: they may belong to another compiler version. The original `root-pch.h` is parsed instead. Clang's dependency file tracks all included headers, and Home's build cache tracks the implementation and compiler arguments. Source/header changes therefore rebuild the owned binding; unchanged builds reuse it.

This is incremental binding ownership, not an independent C++ runtime build. Moving the remaining bindings, generated headers, and vendor build inputs into Home remains part of [the full Bun port](https://github.com/home-lang/home/issues/66).

## Reduced repository-tool runtime identity (#677)

The independent `home-tool` realm deliberately links only the public-C engine
leaves, but it now receives Node compatibility identity from the same
build-level constant as the full Bun-compatible runtime. Its narrow `bun`
compatibility module exports `Environment.reported_nodejs_version` from the
tool build-options module rather than importing WebCore or duplicating the
version. The installed `process` surface exposes matching `version`,
`versions.node`, and `release.name` fields.

The reduced `process.umask()` is also native now. Queries read and restore the
actual libc mask; numeric and octal-string updates replace the process mask and
return its prior value, while invalid values throw before touching native
state. The executable smoke changes the real mask, observes it, and restores
the original value in a `finally` block. Windows retains its platform-neutral
zero result.

`zig build home-tool`, `zig build home-tool-smoke`, and the default `zig build`
aggregate pass. The smoke executes TypeScript through the built tool and checks
exact `v26.3.0`, `26.3.0`, and `node` values in addition to module resolution,
filesystem operations, subprocess environment/cwd behavior, and timeout
handling. The shared process unit additionally covers native umask mutation,
octal parsing, invalid-input rejection, and cleanup of the temporary host
callback. This restores the default build without coupling the tool executable
to the full runtime. The complete native `home_rt` gate passes **1,828 / 19
skipped / 0 failed** with the new unit included.

## Builtin module ownership

The native build also compiles Home's `InternalModuleRegistry.cpp`, `BunWorkerGlobalScope.cpp`, `webcore/JSMessagePort.cpp`, `webcore/JSWorker.cpp`, `webcore/MessagePort.cpp`, `webcore/MessagePortPipe.cpp`, and `webcore/Worker.cpp`, and regenerates the `node:url` and `node:worker_threads` builtins from Home's source. The corresponding external unified objects are excluded. Their other C++ implementations are rebuilt from their ABI-matched external sources; they are not yet Home-owned.

MessagePort and Worker class headers must be byte-identical to the external headers selected by each unified source. Generation rejects drift, missing implementations, or duplicate owned includes before creating output. Class layouts and vtables remain unchanged; the private `HomeMessagePortLifecycle.h` and `HomeWorkerSnapshots.h` supply state-bit constants and internal transport/lifecycle declarations without changing external class layouts. The owned implementations and worker builtin are generated together, and all selected headers are cache dependencies.

`build-support/bundle-native-modules.ts` has an explicit ownership manifest. Only the listed module literals are replaced; all other builtin literal bytes remain those of the configured native build. Bun is currently a build-time TypeScript bundling dependency. The resulting private JSC builtin source is embedded in Home, not loaded from Bun or delegated to a Bun process at runtime.

Home's incomplete source mirror can have different numeric module IDs from the external native build. Generation resolves each referenced module by identity, maps it to the linked registry's enum, and validates each native factory against the linked dispatch table. Wrapped C++ functions additionally require an exact generated wrapper body: target, argument count, display name, visibility, and a unique dispatch entry. It also checks the complete Home error-code numbering against the native error enum. Missing mappings, unsupported Zig/bind calls, mismatched wrappers, unvalidated class IDs, and missing or duplicate replacement literals fail the build instead of silently using stale code. All owned modules are preprocessed and ABI-validated before any output is written. This incremental path does not yet support every builtin; expanding that ownership remains part of #66.

Generated files stay in Home's build cache. The generator does not write into either source tree or modify the external build's generated headers. Compiler depfiles track the external sources and headers used by the rebuilt translation unit.

The generator uses explicit ESM input files so Home's CommonJS package setting cannot wrap a builtin as a module. Leftover import/export syntax is a build error. Native builds using `BUN_DYNAMIC_JS_LOAD_PATH` are rejected because loading external JavaScript from disk would bypass the embedded Home implementation. Bun and C++ compiler executables are cache inputs, so replacing either tool invalidates the associated generated output.

## Checks

- `zig build test -Dfilter=native-bindings` tests compile-command selection and argument normalization.
- `bun test build-support/native_module_abi.test.ts` tests module/native ABI mapping and rejection of missing, ambiguous, or unsupported entries.
- `bun test build-support/bundle-native-modules.test.ts` verifies actual generation inside Home's CommonJS package, complete function grammar, unchanged non-owned literals, paired MessagePort/pipe/worker generation, preservation of external companion sources, and rejection of deliberate error/wrapper/class-header ABI drift. These integration checks skip explicitly when native build artifacts are unavailable.
- `HOME_NATIVE_VM=1 zig-out/bin/home-debug run tests/runtime/native-url-contracts.test.mjs` exercises the embedded URL implementation, including option combinations, serialization delimiters, IDNA, and legacy IPv6 behavior. The exact upstream fixtures are tracked in [#458](https://github.com/home-lang/home/issues/458).
- `HOME_NATIVE_VM=1 zig-out/bin/home-debug run tests/runtime/native-intl-capabilities.test.mjs` verifies capability metadata and real Intl/IDNA behavior in main, worker, and test-runner contexts.
- Native corpus skips and commented-out test bodies remain unsupported coverage, never passing feature checks. Related follow-up: [#456](https://github.com/home-lang/home/issues/456).

### URL port checkpoint

The exact upstream `test-url-format-whatwg.js`, `test-url-format.js`, and `test-url-parse-format.js` fixtures pass through Home's native corpus runner. A concurrent audit of the 169 routed Node-core fixtures reports **157 passing files, 12 unsupported files, 0 failures** (231 passing checks, 12 unsupported checks). The unsupported set still includes explicit upstream skips and the fully commented experimental-warning fixture; this is not 100% suite parity.

The six `tests/runtime/native-*.test.mjs` regressions pass, including the new URL test. The URL test was also run against the old binary and failed as expected, proving it detects a stale builtin. Five build-time generator/ABI tests and three Zig binding-helper tests pass; an unchanged native rebuild reuses all owned artifacts.

For the outer corpus audit, leave `HOME_NATIVE_VM` and `HOME_CORPUS_FULL_VM` unset. The CLI currently treats any nonempty value, including `"0"`, as enabling those overrides; the corpus runner sets the required native child environment itself.

## Node-API and FFI ownership

Home now compiles `packages/runtime/upstream/src/jsc/bindings/napi.cpp`. The old weak placeholders for environment lookup, reference counting, pending exceptions, handle scopes, and cleanup are removed. Real Node-API environments use the complete native binding. The reduced plain-JSC adapter cannot represent that ABI and rejects `.node` loading before opening a library or executing its constructors. Its harness also rejects cached/fabricated addon exports. NAPI and `js/bun/ffi` test files are routed to Home's full native test runner; missing addon build prerequisites are not simulated as success.

`cc()` embeds the four public Node-API headers from `packages/runtime/src/runtime/napi/`, supporting both `<node_api.h>` and `<node/node_api.h>`. It does not require a separate Node installation's header cache. Compiler headers are stored under a content-addressed `home-cc-*` temporary cache and published atomically. First-use initialization is locked across workers; concurrent processes can share the same complete header set. Header setup failures produce an error instead of continuing with missing declarations.

FFI libraries using Node-API retain executable code after `close()` through environment cleanup and the heap's final GC pass. Native values may still hold C finalizers or callbacks after the library object is closed; external-value finalizers can run even after environment cleanup. Releasing TinyCC state or a dynamic library too early caused a reproducible use-after-unmap during shutdown. A post-heap cleanup releases these resources when workers or an explicitly destructed main VM finish; ordinary process exit lets the OS reclaim them. Non-Node-API libraries still release resources immediately; repeated `close()` calls are idempotent.

Relevant regressions (run with `HOME_NATIVE_VM=1 zig-out/bin/home-debug run`):

- `tests/runtime/native-napi-ffi.test.mjs`: independent environments, values, object construction, error state, UTF-16 size handling, and GC liveness.
- `tests/runtime/native-napi-addon.test.mjs`: real modern/legacy addon initialization, callbacks, errors, and GC.
- `tests/runtime/native-ffi-header-cache.test.mjs`: concurrent cold-cache compilation and exact embedded header contents.
- `tests/runtime/native-napi-lifetime.test.mjs`: cleanup hooks and external/instance finalizers after `close()`, using both `cc()` and `dlopen()` in main and worker contexts.
- `tests/runtime/native-napi-bootstrap-safety.test.mjs`: config-free corpus routing and explicit full-VM routing both initialize real modern and legacy addons. The `jsc_bootstrap` unit regression calls the reduced adapter directly and verifies that it rejects Node-API before `dlopen`.

The exact upstream `js/bun/ffi/cc.test.ts` currently reports **8 passing tests, 10 upstream skips, 0 failures** natively. Skips are not passing feature coverage. Full Node-API and dependency-backed addon coverage remains tracked in [#459](https://github.com/home-lang/home/issues/459) and [#66](https://github.com/home-lang/home/issues/66).

## Native print/eval

Native `-p`/`--print` now use JSC's actual evaluation completion value, including statements, TypeScript, imports, top-level await, and promises. Promise completion uses the callbacks registered in the native JSC dispatch table; an arbitrary Zig callback pointer is not valid there. Pending unreferenced work does not keep the process alive. Eval preserves `process._eval`, handles the argument separator, and cleans its exact owned preload on normal completion, errors, and explicit exit.

`tests/runtime/native-print-eval.test.mjs` checks these contracts and checks child stdout for unreferenced timer callbacks, which some upstream stderr-only assertions missed. The native 56-file timer audit currently has **52 assertion files exiting successfully, 2 explicit upstream skips, 2 sandbox listen-EPERM failures, and 0 timeouts**. It is not a 100% pass result. Follow-up: [#460](https://github.com/home-lang/home/issues/460).

At the Node-API/print-eval checkpoint, the native build and unchanged cached rebuild both passed all 11 build steps. All twelve then-existing native runtime regression files passed, including main/worker FFI shutdown with exactly-once environment, instance-data, and external-value finalizers. Main heap destruction now marks termination, matching worker behavior, so finalizers execute immediately instead of being queued on an exiting loop. The unchanged upstream `cli/run/run-eval.test.ts` passed **33 tests / 70 assertions** with existing React 18.3.1 supplied read-only through `NODE_PATH=~/Code/bun/node_modules`; no dependency installation or fixture edits were needed. Five generator/ABI tests and three Zig binding-helper tests also passed.

## Worker message ownership and exit guards

Home now generates the worker builtin together with its owned native MessagePort implementation. `receiveMessageOnPort()` distinguishes an empty queue from every payload, including `undefined`, `null`, `false`, `0`, `-0`, `NaN`, empty strings, and BigInts. Native deserialization returns an ordinary object with an own `message` data property; it does not invoke an inherited setter. Deserialization failures propagate instead of storing an empty internal JS value. The worker builtin consumes that envelope directly. This private contract must be rebuilt on both sides together.

`tests/runtime/native-worker-message-presence.test.mjs` covers main and worker contexts, FIFO order, empty queues, descriptors, cyclic/shared clones, transferred buffers and ports, and interleaved synchronous/asynchronous consumption. Close-event lifecycle coverage is now in `tests/runtime/native-worker-close-events.test.mjs`, tracked in [#462](https://github.com/home-lang/home/issues/462). The original pending regression passed and was replaced by that broader suite.

The worker builtin now includes the current upstream transfer packing, rollback, and orphan-file-descriptor cleanup. Its `fs`/FileHandle, events, streams, and shared internal dependencies still use the configured external builtin literals. Owning `worker_threads.ts` does not mean those dependencies or all worker features have been ported. Full worker ownership and message coverage are tracked in [#461](https://github.com/home-lang/home/issues/461).

Exit dispatch uses a one-shot flag in each Home VM, replacing the process-wide C++ static that let the first worker suppress later workers' and the main process's `exit` listeners. The guard is set before user callbacks and is independent of writable `process._exiting`. Worker shutdown marks the VM as shutting down after user exit listeners, before Node-API cleanup, so thrown exit assertions still report errors and failure status. Fatal worker callbacks report through the existing parent-error/termination path instead of entering a main-thread-only exit/panic shortcut. A termination request also stops the worker's `beforeExit` drain even if the failing callback scheduled referenced work. Ordinary `beforeExit` rescheduling is preserved. `tests/runtime/native-process-exit-dispatch.test.mjs` checks natural and explicit exits, sequential workers, reentrancy, exit-code changes, rescheduled work, a real failing Node `common.mustCall` check after a worker exits, and throwing worker exit/beforeExit/nested-exception guards. Follow-up: [#463](https://github.com/home-lang/home/issues/463).

Standalone worker fixture exit-zero results from before this exit-dispatch fix are provisional: their final assertion guards and cleanup could have been suppressed. They must be rerun with the per-VM guard active before being counted as logical passes. Native test-runner assertions are reported separately.

### Worker/exit verification checkpoint

At the worker/exit checkpoint, the native build and unchanged cached rebuild both passed **12/12 steps**. All **14 then-existing native regression files** passed, including the eight subprocess scenarios in the exit-dispatch regression. Six generator/ABI tests (43 assertions) and three Zig binding-helper tests passed.

That bounded upstream worker rerun reported **30 passing native tests, 3 upstream skips, 0 failures** (552 assertions across five files), plus **11 passing standalone fixtures** with exit guards active. A deliberately missed `common.mustCall` failed with status 1 and its positive control succeeded. The FileHandle fixture's temporary file was genuinely removed by its exit hook. Skips are not passing feature coverage; close events were still a known failure at that checkpoint.

Adjacent unchanged fixtures still pass: print/eval **33 tests / 70 assertions**, and the four-file FFI shard **14 passing tests, 11 upstream/platform skips, 0 failures / 23 assertions**. The full port is not complete. Test runs use bounded subprocess concurrency and per-run temporary directories; superseded owned build outputs are removed only after replacement binaries are verified.

## Native MessagePort close lifecycle

Close is now a native pipe control notification. Local closure retains the local inbox for synchronous receive until close completion; the peer receives accepted messages in FIFO order before its close event. Unstarted endpoints register for notifications without consuming data. A peer-close notification that encounters unread data stalls until message delivery starts or a synchronous read reaches the empty queue. An immediate synchronous pop before the initial notification arrives preserves that already-queued wakeup.

Transfers close the old wrapper asynchronously, not the transferred endpoint. Drains validate both context and wrapper identity, including same-context transfer inside a handler. Pending close events keep wrappers alive through GC; dispatch releases listeners and context ownership. Shutdown never executes close listeners in a stopped VM. Iterative disposal closes unread transferred endpoints without recursive teardown. Strong port snapshots are released outside pipe locks to avoid destructor reentrancy deadlocks.

Teardown GC can destroy ports before their stopped context leaves the global registry. Scheduling new local drains then would strand pipe references in an event loop that cannot run. Scheduling first enters the owning context, checks its VM state outside the registry lock, and only then queues asynchronous delivery. This avoids reading another thread's VM state or releasing native captures under the registry lock. Live remote peers still receive notifications. General cancellation of already-queued remote C++ tasks is separate work in [#465](https://github.com/home-lang/home/issues/465).

The worker builtin adapts Node's optional `close(callback)`; native code owns local, peer, transfer, and teardown delivery. Repeated close is idempotent, duplicate callback identity is preserved, and late callbacks do not replay an event. Both callbacks and `.on('close')` listeners receive the close event object. The earlier zero-argument `.on('close')` implementation was incorrect; native Node controls exposed it during the parent-port checkpoint below.

The pending-local-close window is tracked in [#466](https://github.com/home-lang/home/issues/466). Outgoing delivery, asynchronous local message dispatch, and transferring the closing endpoint stop immediately, but synchronous receive still consumes accepted data, including new peer sends before completion. The native detached flag remains set for serialization validation; the existing post-detachment state distinguishes local close from a transferred-away wrapper, which cannot read or close its replacement. Class layouts remain unchanged. Close completion discards remaining local data iteratively before callbacks. Orphaned endpoints and context destruction discard immediately, without a pending receive window.

Posting through an inactive sender still validates and serializes its transfer list. Transferred buffers detach, and transferred ports become orphaned and close; a former peer or replacement endpoint can be consumed this way without being delivered. This is separate from transferring the inactive sender itself, which remains invalid. `tests/runtime/native-worker-pending-close.test.mjs` checks these contracts against Node controls; the earlier presence regression now positively checks the pending queued payload instead of asserting Home's former immediate-empty behavior.

### Initial close-lifecycle verification checkpoint

At the initial close-lifecycle checkpoint, the native build and unchanged rebuild passed **13/13 steps**. All **15 then-existing native regression files** passed. The close suite had **13 bounded cases**, also passing under Node 24.18.0 with only its executable guard removed. It checked pending-listener survival separately from collection: WeakRefs to 36 ordinary and 72 orphan/transfer wrappers cleared, a strongly retained positive control survived, and the child exited naturally. This did not prove freedom from every native allocation leak.

The pipe suite reports **10 passing tests, 3 upstream skips, 0 failures / 516 assertions**. This includes one explicit Home fixture correction: `js/web/workers/message-port-pipe.test.ts` retains its `FinalizationRegistry` through the report and then releases it. The pristine fixture reported zero callbacks because the registry itself became unreachable before deferred close made its targets collectable. Retaining only the registry produced all 200 finalizations; no target was retained and no assertion was weakened. The external Bun source tree remains unchanged. FileHandle and transfer/terminate standalone fixtures also pass, with real exit cleanup.

At that checkpoint, the unchanged closed-port leak suite passed **4 tests / 10 assertions**, including 20,000 nested transferred endpoints. The unchanged worker context-destruction leak test passed **1 test / 3 assertions** on three isolated runs. Before the scheduling gate it failed consistently at +34.14, +34.58, and +34.16 MB RSS; the original 30 MB limit was unchanged. These three corpus files together reported **15 passing tests, 3 upstream skips, 0 failures / 529 assertions**. The later pending-close checkpoint records why the completed-closure memory fixture subsequently needed an explicit asynchronous wait.

Eight generator/ABI tests (69 assertions) and four Zig binding-helper tests pass. Five additional consecutive generator runs passed after one host Bun startup SIGTRAP; the macOS crash report identifies `pthread_jit_write_protect_np`, not a generator assertion. That host/tooling incident is not counted as a passing run or hidden by retries. Full worker ownership, skipped coverage, and the complete Bun port remain open in #461 and #66.

### Historical queued-transfer ownership regression

Before the incoming-inbox fix, `tests/runtime/worker-queued-transfer-close.pending.mjs` intentionally failed on [#465](https://github.com/home-lang/home/issues/465). One worker blocked a timer callback for a finite interval. The parent queued one transferred port and terminated the worker before delivery. The surviving peer never closed, while the normal-delivery positive control did. That bounded test demonstrated retained incoming-message ownership without large allocations or an RSS threshold. It now passes and is superseded by the broader seven-case native inbox suite below; it is no longer a pending failure. This does not establish cancellation or reclamation of the native task itself. General task admission, cancellation, and thread-affine cleanup remain open; deleting arbitrary queued callbacks is insufficient.

At that checkpoint, the linked Worker implementation was external (`UnifiedSource-src_jsc_bindings_webcore-5.cpp`). Its `dispatchExit` already released the create-time C++ reference through the pre-enqueue hook; the corresponding Home mirrored source was stale. That mirror discrepancy was not the runtime cause of #465. The following inbox checkpoint takes ownership of that implementation while preserving the hook.

### Pending-close verification checkpoint

At the pending-close checkpoint, the build and unchanged rebuild passed **13/13 steps**. All **16 then-existing native regression files** passed. The new pending-close suite passed **15 cases** on three fresh Home runs and three Node 24.18.0 control runs. The prior 13-case close suite, main/worker message-presence coverage, Node-API/FFI lifetime checks, eval, and exit-dispatch regressions remained passing. The FileHandle and transfer/terminate standalone fixtures passed with natural exits and actual file cleanup. Eight generator/ABI tests (69 assertions) and four Zig binding-helper tests passed.

The focused pipe, closed-port, and context-destruction corpus shard reports **15 passing tests, 3 upstream skips, 0 failures / 529 assertions**, with explicit fixture adaptations recorded. In addition to the earlier FinalizationRegistry correction, `message-port-closed-leak.test.ts` now waits for bounded close-event completion before measuring completed-closure memory. Its original synchronous measurement observed legitimate pending inboxes (+333.06, +132.28, and +132.30 MB), not proof of a post-close leak. The corrected test preserves every payload size, iteration count, memory threshold, and outer assertion. A small unstarted-peer sentinel keeps the sender live while the destination closes, preserving the closed-destination send path. The 20,000-endpoint test waits for the final orphan peer to close before reporting success, proving the cascade completed. The external Bun source tree is unchanged.

Node controls avoid reading inside a close callback or its immediate continuation, which reproducibly crashes Node 24.18.0; terminal reads happen after callbacks unwind. No crash is treated as desired behavior. At that checkpoint, the independent #465 queued-transfer regression still failed with its positive control passing. Neither those focused results nor upstream skips established full Bun parity.

## Worker incoming-inbox shutdown

Home now owns `webcore/Worker.cpp` for the bounded incoming-message fix in [#469](https://github.com/home-lang/home/issues/469). Its baseline was synchronized with the implementation actually linked from Bun commit `4982b91e3702094330f3be3883354c52b8c01323`, rather than the older Home mirror. This preserves the three-argument `postTaskTo` pre-enqueue reference-release hook, the module-loader lock during teardown, and the existing native error-dispatch ABI. `Worker.h` is byte-identical to the selected external header; there is no class-layout change.

When the worker has stopped, `dispatchExit` publishes `Closing`, extracts its incoming inbox, and resets its scheduled-drain flag under the relevant locks. Destruction happens after those locks are released because transferred endpoints can close other pipes and post tasks. Incoming messages racing shutdown either join the extracted batch or are rejected before buffering under the same inbox lock. Startup only transitions from `Pending` to `Running`, so it cannot reopen a closing worker. `terminate()` remains a termination request; parent-bound accepted messages and their delivery order are unchanged.

This releases queued transferred resources even when JavaScript retains the terminated Worker and no GC runs. It does **not** cancel generic C++ tasks, reclaim every queued native allocation, or settle separately owned heap-snapshot requests. The existing create-time reference-release hook was already present in the linked external Worker and was not the cause of the retained inbox.

### Incoming-inbox verification checkpoint

The native build and unchanged cached rebuild passed **14/14 steps**. All **16 previously existing native regression files** passed, and `tests/runtime/native-worker-inbox-shutdown.test.mjs` passed its **seven bounded cases on both Home and Node 24.18.0**. These cover normal delivery, retained-Worker cleanup without GC, repeated cancelled and late transfers, and normal/cancelled worker-local transfer callbacks. Cancelled handlers must not execute. Peer closure demonstrates message-resource cleanup, not reclamation of every underlying task allocation.

The original eight-case control suite passed under Node 24.18.0. Home's failing nested-worker case was separated into `tests/runtime/worker-nested-termination.pending.mjs`: that standalone case passes on Node but fails on Home because one cancelled child handler still executes. It remains an explicit failure in [#470](https://github.com/home-lang/home/issues/470), not a skip or an eighth Home pass.

The pipe, completed-closure leak, and isolated context-destruction corpus tests passed **15 tests, with 3 upstream skips and 0 failures / 529 assertions**. The previously documented Home fixture adaptations remain explicit; thresholds and workloads were not relaxed. Both standalone FileHandle and transfer/terminate fixtures passed with natural exit guards and actual cleanup. Build-time verification passed **8 generator/ABI tests / 84 assertions**, **4 Worker source-contract tests / 25 assertions**, and **4 Zig binding-helper tests**. Source-contract checks are separate from native execution evidence.

### Remaining shutdown work

The admitted ScriptExecutionContext C++ task tranche is complete in [#565](https://github.com/home-lang/home/issues/565). [#465](https://github.com/home-lang/home/issues/465) remains open for producers that bypass the identifier registry, non-C++ task families, and late admission after broader VM shutdown. [#468](https://github.com/home-lang/home/issues/468) tracks work-pool producer quiescence: an in-flight native job is not the same thing as an event-loop queue entry. [#470](https://github.com/home-lang/home/issues/470) tracks nested-worker termination and ownership.

## Worker ScriptExecutionContext task cancellation (#565)

Worker shutdown now removes its ScriptExecutionContext from the identifier registry while holding the same lock used through `postTaskTo()` lookup and enqueue. This waits for earlier identifier-based producers and rejects later ones before queue cancellation begins. The early removal is recorded outside the class, preserving the pinned native layout; `GlobalObject` destruction consumes that record instead of removing the context twice.

The event loop then drains both its local FIFO and concurrent MPSC queue. Ordinary C++ EventLoopTasks are deleted without executing their callback. Cleanup-tagged tasks perform their native cleanup action on the owning context thread while the context is still alive. Cleanup destructors may enqueue more C++ work, so cancellation repeats to a fixed point. Non-C++ task tags retain their order and remain owned by their separate shutdown protocols. No arbitrary JavaScript is dispatched into the stopped worker.

Home owns `ScriptExecutionContext.cpp` through a generated `HomeScriptExecutionContext.cpp`, which preserves every sibling implementation and its order from the linked build's own `UnifiedSource-src_jsc_bindings-4.cpp`. It is produced by `build-support/bundle-native-modules.ts` on the same path as the other owned units: each sibling include is rewritten to its external ABI-matched source, the owned source must appear exactly once, and `ScriptExecutionContext.h` is checked against the external header's class ABI. Deriving the sibling set from the linked bundle rather than a checked-in copy is what keeps the replacement object and the objects it links beside describing the same partition — a checked-in list only matches the one build it was written from, and a bundle it disagrees with drops or duplicates a translation unit.

`native-worker-cpp-task-shutdown.test.mjs` uses exact process-wide counters. Its natural-drain control executes one ordinary probe callback and one cleanup action. Its terminated worker leaves the ordinary callback unexecuted, deletes that task exactly once, and performs the cleanup-tagged task and its action exactly once. The ordinary probe enters the local FIFO and the cleanup probe enters the concurrent queue.

Verification for this checkpoint:

- Native debug build: **20/20 steps**.
- Runtime units: **1,815 pass / 19 skip / 0 fail**, with **22/22 build steps**.
- Native binding build helpers: **5/5**.
- Aggregate runtime regressions: **37/38 pass**. Every worker, snapshot, NAPI, FFI, and lifecycle file passes. `native-package-run.test.mjs` has one pre-existing config-diagnostic failure that reproduces on the unchanged pre-checkpoint ReleaseFast binary; it is preserved in [#566](https://github.com/home-lang/home/issues/566), not counted as a pass.
- Focused Pickier, Zig formatting, and diff whitespace checks pass.

This closes admitted identifier-based C++ task ownership for workers. It does not quiesce `EventLoopTaskNoContext` work-pool jobs ([#468](https://github.com/home-lang/home/issues/468)), make every Zig task tag cancellable, cover producers holding raw VM pointers, establish other-platform execution, or complete [#66](https://github.com/home-lang/home/issues/66).

At that checkpoint, `tests/runtime/worker-heap-snapshot-cancellation.pending.mjs` was a bounded Home failure in [#471](https://github.com/home-lang/home/issues/471): the snapshot promise remains unsettled after worker termination, producing a deadline failure and exit status 1. The probe accepts either a resolved readable stream or `ERR_WORKER_NOT_RUNNING`, since snapshot work may finish before cancellation. It checks settlement and the stream interface, not snapshot contents. Node 24.18.0 can resolve the promise, but both consuming the stream and immediately destroying it without consumption produced SIGSEGV during this race, including after printing the settlement message. Therefore no passing Node snapshot control is claimed; a printed success message before a crash is not a successful run. Reproducing that crash is not a compatibility requirement.

The passing inbox checkpoint does not close these issues or establish full Bun suite parity. Missing functionality, pending failures, and upstream skips remain outside passing feature coverage under [#66](https://github.com/home-lang/home/issues/66).

## Nested worker shutdown

Home now propagates termination through the native worker ancestry and waits for each direct child's final resource-cleanup publication before destroying its parent's VM ([#470](https://github.com/home-lang/home/issues/470)). Registration and ancestry traversal share the live-worker registry lock, so a child created during termination inherits the request. Completion is published after exit-task enqueueing and thread-local cleanup; observing zero cannot race the final wake against destruction of the parent's embedded counter.

Nested exit tasks are explicitly marked and published while their parent VM is protected by that child counter. During shutdown, the parent performs only those native cleanup callbacks, releasing the child poll reference and captured Worker reference on the owning thread without dispatching JavaScript into the stopped parent. Normal parent execution still receives child exit events. Unrelated queued tasks are not executed or treated as safely cancelled by this path. General cancellation and native producer quiescence remain [#465](https://github.com/home-lang/home/issues/465) and [#468](https://github.com/home-lang/home/issues/468).

The main-thread wait now returns whether all workers completed. If its deadline expires, process exit must not free shared resolver/VM state underneath outstanding workers. Nested parents retain their VM while waiting; this is a resource-lifetime barrier, not an OS thread join or proof that every native operation can be interrupted.

### Nested shutdown verification checkpoint

- Native build and unchanged rebuild: **14/14 steps**.
- All **17 existing native runtime regression files** pass on the rebuilt Home executable.
- `tests/runtime/native-worker-nested-shutdown.test.mjs` adds **five passing cases**: parent termination with queued transfers; normal, explicit, and unreferenced parent exit; and a three-level descendant branch with a sibling. Three consecutive native runs, an additional run with `BUN_DESTRUCT_VM_ON_EXIT=1`, and two Node controls pass. The old Home binary fails the original cancelled-child callback assertion.
- Exact native corpus execution with **both** `HOME_NATIVE_VM=1` and `HOME_CORPUS_FULL_VM=1`: pipe, completed-close leak, and context-destruction suites report **15 pass, 3 skip, 0 fail / 529 assertions**. The three skips are upstream debug/sanitizer guards, not passing coverage. The existing documented fixture adaptations are unchanged.
- Three standalone upstream worker fixtures pass through native Home: nested termination, message-port transfer/termination, and termination during transfer-list iteration. The outer corpus adapter was checked separately and its results are not substituted for the full VM.
- Generator/ABI/source guards: **12 tests / 109 assertions**; native build helpers: **4 Zig tests**. Focused Pickier lint and Zig format checks pass. The full Bun suite and other platform builds were not run for this checkpoint.

The normal-exit control initially exposed another real gap: `fakeParentPort.close()` is a no-op. The descendant test now uses a one-shot message listener to test normal child exit independently of closing that port. `tests/runtime/worker-parent-port-close.pending.mjs` preserves the separate failure: Home times out waiting for natural exit, while the exact Node control closes once and exits successfully. This remains open in [#477](https://github.com/home-lang/home/issues/477); it is not counted among the 18 passing native regression files. The snapshot cancellation probe also still fails with an unsettled promise in [#471](https://github.com/home-lang/home/issues/471).

### Publication

The 65 prior local port commits through `6de9852ea8443c3b5d4a58dcdbcf11944456fd2e` were recovered from the existing separate Git metadata and published on `codex/runtime-port` on 2026-08-27. Their original hashes and sole Chris Breuer author/committer identities were preserved, with no coauthor trailers or force push. Publication on this branch is not a merge into `main` or a claim of complete Bun ownership.

## Native worker parent port

The `fakeParentPort` JavaScript stand-in is removed. Before evaluating a worker's entry point, Home creates a real native `MessagePort` endpoint. Its virtual peer belongs to the native Worker transport. Startup inbox migration and subsequent parent sends share a registry/inbox lock order, preserving FIFO order even before the worker is online. Synchronous receive reads the same pipe queue as asynchronous delivery, including falsy and `undefined` payloads. Transferring the endpoint uses the existing native transfer machinery and retains its original Worker peer.

Outgoing port messages enter the existing parent-bound native inbox after normal structured-clone and transfer validation. The registry lifetime is bounded by the worker's create-time reference; shutdown unregisters and closes the virtual peer on the worker thread before its VM is destroyed. Resource destruction happens outside the registry lock. Close remains asynchronous and does not terminate other worker resources. The Web Worker global event surface still starts native delivery and receives the same deserialized value and transferred endpoints, without cloning transfers twice.

`BunWorkerGlobalScope.cpp` and `JSMessagePort.cpp` are now compiled from Home sources with byte-identical external class headers. Message-listener references use the same native ref state as explicit `ref()`/`unref()`, so unref can release a listening parent port. Clearing `onmessage` releases its reference, while an `onmessageerror` handler does not acquire one. These changes also correct the corresponding transferred-MessagePort behavior. The EventEmitter adapter now forwards the close event to `.on('close')` listeners, as verified against Node 24.18.0.

Verification for [#477](https://github.com/home-lang/home/issues/477):

- Build and unchanged cached rebuild: **16/16 steps**. All **19 native runtime regression files** pass.
- `tests/runtime/native-worker-parent-port.test.mjs`: **11 Home scenarios**, including synchronous/pending-close receive, reference transitions, repeated asynchronous close, continued timer work after close, self-transfer rejection, transfer to a descendant, and the Web Worker global surface. **10 shared scenarios pass two Node control runs**; the Web Worker extension is Home-only. Two further native runs with main-VM destruction pass.
- The descendant test once again uses a persistent parent-port listener and real `parentPort.close()` for normal exit. It no longer needs the temporary one-shot isolation used before this fix.
- **15 byte-identical upstream Node worker fixtures pass**, covering parent-port references, onmessage clearing, transfer/termination, SharedArrayBuffer, and WebAssembly module/thread transfer.
- Unmodified guard behavior in the three native worker suites reports **15 pass, 3 debug/sanitizer skips, 0 fail / 529 assertions**. Separately, a temporary derivative enabled all three guarded stress bodies without altering their assertions: **13 pass, 0 fail / 525 assertions**, including concurrent channel creation and cross-thread message/microtask ordering. This is additional native stress evidence, not an ASAN or UBSan run. The temporary file was removed.
- **12 generator/ABI/source-contract tests / 123 assertions** and **4 Zig build-helper tests** pass. Newly owned class headers participate in pre-generation ABI checks and cache inputs. Focused test/build-helper Pickier checks and Zig formatting pass; the builtin source retains its existing quote-style warning.

The historical parent-port pending regression is now the active native suite above. At the parent-port checkpoint, general queued-task cancellation (#465), producer quiescence (#468), and snapshot request settlement (#471) remained separate work; the snapshot implementation is described below. This checkpoint does not establish full Bun ownership, whole-suite completion, or other-platform verification.

## Snapshot request ownership and cancellation (#471)

The snapshot round trip now uses a locked native registry. Each request owns its parent VM's `Strong<JSPromise>` and optional completed JSON payload. Creation, settlement, cancellation, and handle destruction run only on the parent thread. Worker tasks and return notifications carry monotonically unique integer IDs; they do not capture a Strong handle, Worker reference, or JSON payload. Cancelling a request makes a late notification inert and releases any already-produced payload independently of whether the generic task object is reclaimed.

Worker exit cancels outstanding requests before publishing the parent-visible exit event. A live parent receives `ERR_WORKER_NOT_RUNNING`; successful requests still generate real V8-format JSON and return a readable stream. Main and worker `VirtualMachine.onExit()` clear all requests owned by that VM after user exit listeners and before native cleanup hooks or JSC destruction, without executing promise reactions in a stopped context. Worker completion racing parent shutdown can only publish into an existing request under the registry lock.

`JSWorker.cpp` is now compiled from Home inside the same owned unified translation unit as `MessagePort.cpp`. Generation replaces both sources together, rejects missing/duplicate includes for either, and validates the unchanged `JSWorker.h` ABI. The generated source uses the configured JSC promise rejection signature rather than the stale mirrored overload.

The historical failing snapshot probe above is promoted to `tests/runtime/native-worker-heap-snapshot.test.mjs`. The suite checks six concurrent cancellation settlements, four outstanding requests during worker self-exit, rejects after exit, validates nine concurrent snapshots and a live heap sentinel under parent GC, stops nested parents with blocked/running snapshot children, and destroys the main VM with outstanding requests. The running-child case allows time for return delivery but does not claim deterministic control of native task scheduling. Node's previously observed snapshot/termination crash is not a required or passing control; normal snapshot validation is tested separately.

This addresses snapshot request and payload ownership, not arbitrary native task object reclamation (#465), native producer quiescence (#468), all heap-snapshot options, or complete Bun-suite parity. Native ownership assertions and repeated subprocess tests are not a sanitizer run.

Verification for this snapshot checkpoint:

- Native build and unchanged cached rebuild: **16/16**. After shared cache files disappeared during concurrent builds, verification used isolated caches: `ZIG_GLOBAL_CACHE_DIR="$PWD/zig-out/snapshot-global-cache" zig build debug -Denable_jsc=true -j1 --cache-dir zig-out/snapshot-cache --summary all`. The missing-cache attempts were failures, not passes.
- **All 20 native regression files pass.** The six-scenario snapshot suite passes four complete runs, including two with `BUN_DESTRUCT_VM_ON_EXIT=1`. Its cancellation case fails on the prior installed binary with the original unsettled-promise deadline.
- **16 byte-identical upstream Node worker fixtures pass**, now including `test-worker-heap-snapshot.js`. That snapshot fixture also passes in Node, as does the nine-snapshot concurrent-GC scenario with only its Home executable guard removed and the normal-success block selected. No Node termination-race pass is claimed.
- The byte-identical upstream `worker_heap_snapshot_gc.test.ts` and its fixture pass the full native workload: **15 attempts × 300 completed snapshots = 4,500 snapshots**, **1 test / 15 assertions**, without shrinking the workload. The harness launches `process.execPath`, which is the native Home executable in this run.
- The three strict native MessagePort suites remain **15 pass / 3 existing debug-sanitizer guard skips / 0 fail / 529 assertions**. Both `HOME_NATIVE_VM=1` and `HOME_CORPUS_FULL_VM=1` were set for corpus runs. Skips are not passes.
- The unmodified full `worker_threads.test.ts` reports **33 pass / 1 timeout / 1 between-test error**; all three snapshot cases pass, but the file is **not green**. At this snapshot checkpoint, Home's native CLI ignored `-t getHeapSnapshot`: its manual context setup discarded that flag instead of setting the existing test-filter options ([#481](https://github.com/home-lang/home/issues/481)). Bun's control correctly reports 3 pass / 31 filtered out.
- The full-file timeout is the unchanged 100 MiB eval-source leak fixture's five-second deadline. The exact standalone fixture passes its existing memory-growth threshold in native debug in 20.22 s, versus 2.20 s in Bun. This is not evidence of a retained-source leak; optimized-build timing and the original deadline remain unresolved in [#482](https://github.com/home-lang/home/issues/482). No workload, threshold, or deadline was changed.
- Generator/ABI/source-contract checks: **12 pass / 135 assertions**; Zig binding-helper tests: **4/4**. Focused Pickier and Zig formatting checks pass.

Snapshot requests explicitly wait for `online` in the regression. A five-run startup-order control shows both Home and Bun can emit a user message before `online` while top-level code is still running; Node emits `online` first. A message handshake alone is therefore insufficient to prove a snapshot request was admitted. The blocked-work tests schedule their work after startup so they exercise cancellation of real queued requests rather than immediate pre-start rejection.

## Worker eval-source optimized admission (#482)

The unchanged `eval-source-leak-fixture.js` creates one warmup worker and five measured workers from 100 MiB source strings, forces collection between runs, and rejects 500 MiB or greater RSS growth. The historical native Debug execution passed that memory contract but took 20.22 seconds, exceeding the parent test's original five-second deadline. Debug and optimized timings remain reported separately.

A supported JSC-enabled ReleaseFast build passes **18/18 build steps**. On that binary, the byte-identical standalone fixture exits successfully in **2.875 seconds** without changing its source size, iteration count, collection loop, memory threshold, or parent deadline. The complete byte-identical `worker_threads.test.ts` passes **34 tests / 153 assertions / 0 failures** in **2.788 seconds**; its `eval does not leak source code` case completes in **2,046.96 ms**. The earlier late cleanup assertion is absent because the subprocess finishes naturally before the unchanged deadline. These results establish optimized Darwin admission for the original workload, not Debug performance parity, Linux/Windows execution, or complete worker/runtime parity under [#66](https://github.com/home-lang/home/issues/66).

## Native test CLI option integration (#481)

`runTestsViaVM` now initializes `Command.Context` through the existing native `Arguments.parse` implementation. The manual flag-skipping loop and line-based bunfig preload extractor are removed. A normalized parser argv is kept separate from `bun.argv`, so native code still observes the original executable and invocation. Test/runtime/transpiler options and real bunfig parsing share the native parser instead of maintaining a second partial grammar.

This restores lazy command parameter/help declarations, missing CLI environment descriptors, and configuration slots. `--title` writes the value used by `process.title`. Fatal CLI diagnostics now flush and exit with status 1 through `Global.crash()`, matching Bun instead of panicking. Output now distinguishes direct writers from per-thread buffered writers, restores buffering scopes, and preserves an existing terminal newline. Coverage tables and CLI summaries consequently retain Bun's ordering. `GITHUB_ACTIONS=false`/`0` no longer enables CI groups. Crash-reporting and AI-agent detection are not completed by these configuration/output fixes.

The existing `tests/runtime/native-node-core-cli.test.mjs` checks filter aliases, inline/separate/duplicate values, nested-name regexes, file ordering, `--`, empty/no-match patterns, invalid arguments, retry/rerun/bail, timeout, only, empty directories, config selection and validation, preload aliases, defines, title, JUnit/dots, deterministic seeds, file sharding, and actual concurrent execution limits. Fixtures record `process.execPath` and test-body execution. The poison body must never execute when excluded; invalid input must stop before loading user code. Unknown runtime flags retain Bun's permissive behavior. Optional `--config` uses its explicit `--config=path` form, as confirmed by Bun controls.

The expanded regression fails on the previous native binary because the excluded poison test executes. Its shared CLI block passes under Bun 1.3.14; the native checks also retain their Home-executable guard. These controls do not substitute Bun execution for Home results.

Final native build and unchanged cached rebuild pass **16/16 steps**, using the isolated cache command documented above. **All 20 native regression files pass**, including the expanded CLI suite after the buffering and invalid-seed diagnostic fixes. Focused Pickier, diff whitespace, and Zig format checks pass for the changed CLI/output files. The two shared `home.zig` and full crash-handler files retain pre-existing enum-builtin formatter migrations; those unrelated rewrites were not included.

Verification includes the unchanged upstream suites for bunfig options (**5 tests / 17 assertions / 1 snapshot**), path-ignore patterns (**10 / 38**), retry/repeat hooks (**12 / 7**), immediate concurrency (**2 / 8 / 2 snapshots**), and full coverage (**12 / 27 / 10 snapshots**). The ordinary concurrency file passes **6 tests / 15 assertions / 3 snapshots** when run from the original Bun checkout, preserving its literal `test/js/...` snapshot paths. The snapshot filter now runs exactly **3 tests / 7 assertions**, with **31 filtered out** and no failures. Together these seven native commands execute **50 passing tests / 119 assertions**; the filtered cases are not passes. Tests and snapshots are unchanged from the selected Bun source. The matching Bun controls for configuration, coverage, path ignores, and ordinary concurrency pass too.

The wider option audit exposed separate native feature gaps: fresh-global/module-record isolation in [#484](https://github.com/home-lang/home/issues/484), and parallel coordinator/worker IPC in [#485](https://github.com/home-lang/home/issues/485). The unchanged isolation selection reports **1 pass / 3 fail / 15 filtered out**, reaching the parked `JSC__IdentifierArray__create` bridge; Bun reports **4 pass / 0 fail**. The unchanged parallel selection reports **0 pass / 3 fail / 24 filtered out**, returning `ParallelTestCoordinatorNotImplemented`; Bun reports **3 pass / 0 fail**. No flags, assertions, or workloads were removed to count those as passing.

Full worker-file timing remains unresolved in [#482](https://github.com/home-lang/home/issues/482). This CLI checkpoint does not establish full Bun parity, all CLI/runtime feature implementations, complete native ownership, or other-platform verification.

## Native isolated test globals and resource release (#484)

The native module-record path now calls the actual C++ identifier-array, variable-environment, and `JSModuleRecord` functions instead of local weak panic implementations. Home owns `BunAnalyzeTranspiledModule.cpp` in the WorkerGlobalScope unity object. Generation checks its header against the selected external ABI before producing output. Cached metadata validates identifier bounds, attribute tags, string lengths, and record lengths before indexing the native identifier array. The bridge reads the metadata without taking ownership: C++ either releases it immediately or retains it on the cached SourceProvider until that provider is destroyed.

The current C++ requested-module ABI includes an import-phase boolean missing from Bun's historical Zig declarations. Home passes evaluation phase explicitly for its existing metadata producer. This does **not** implement deferred-import syntax or its serialized phase representation.

Before replacing an isolated global, Home now closes watchers without emitting close listeners, stops registered servers through their native lifecycle, retires the file's watch-file scheduler, and cancels JS timers from both real and fake heaps. Heap traversal runs under the timer lock; cancellation runs after unlocking. AbortSignal timeout cancellation releases its extra native reference without dispatching an abort event. The Home-owned `JSAbortSignalCustom.cpp` checks an atomic timeout-activity flag, so a cancelled timeout box still owned by the signal does not keep the wrapper alive through GC opaque roots. The AbortSignal class header remains unchanged and is checked against the external ABI.

The watch-file registry removes entries on the JS-thread close path, before a work-pool task can free the watcher. Closed state is atomic; scheduler work cannot be enqueued twice while its intrusive node is in flight. Retirement disarms the scheduler, waits for active work, drains queued references, and prevents late timer-update tasks from rearming it. Those queued updates hold their own native references. This is watch-file scheduler cleanup, not general work-pool shutdown completion (#468).

Server configuration teardown now balances protected fetch, error, Node HTTP, and WebSocket callbacks. Reloading transfers the new references explicitly, including repeated identical functions, and releases discarded callbacks. These releases happen when their owning config is destroyed or replaced; stopping a server does not prematurely discard handlers still needed by its JS wrapper or pending requests.

The unchanged upstream isolation file passes **19 tests / 67 assertions**, including three additional consecutive full runs. The added cases in `native-node-core-cli.test.mjs` execute eight fresh files for each of two modes: explicitly closed/reloaded handles plus pending watch-file work and long AbortSignal listeners; and fake timers plus long AbortSignal listeners. They assert fresh globals, actual Home execution, all file bodies, and a maximum of four live globals. Before the final GC fix, the long AbortSignal case retained all eight globals; afterward the focused probe plateaus at two to three. No upstream workload, assertion, or deadline was changed.

All **20 native regression files** pass. The seven CLI verification commands above remain green (**50 tests / 119 assertions**). Adjacent unchanged upstream checks pass for watch-file scheduling (**9 tests / 30 assertions; 2 platform skips**, including 1,000 watchers), discarded WebSocket reload handlers (**1 / 3**), server stop with pending requests (**2 / 3**), the server reload selection (**1 / 2; 200 filtered out**), AbortSignal behavior (**5 / 12**), and abort listener lifetime (**5 / 6**). These selected passing commands total **92 upstream tests / 242 assertions**; neither filtered nor skipped cases count as passes. The AbortSignal file's existing spawn subtest only checks absence of a failure glyph, so that subtest alone does not prove its child executed every intended assertion; the native lifecycle checks and remaining direct timeout/reason assertions provide separate evidence.

The native build and unchanged cached rebuild pass **17/17 steps**. Generation/ABI tests pass **8 tests / 135 assertions**, including source ownership rejection and AbortSignal header drift. Focused Pickier and whitespace checks pass. Three untouched legacy enum-builtin expressions in otherwise changed AbortSignal, FSWatcher, and Timer files still trigger Zig 0.17 formatter migrations; unrelated rewrites were left out.

Verification also exposed separate failures: the full fake-timer semantics file ([#490](https://github.com/home-lang/home/issues/490)) reports **16 pass / 14 fail / 65 assertions**, both before and after this isolation work, while installed Bun 1.3.14 passes **30 / 83**. The deferred-import selection ([#491](https://github.com/home-lang/home/issues/491)) fails in the parser (**0 pass / 1 fail / 19 filtered out**). Installed Bun 1.3.14 itself fails four newer cases in the full isolation file (**15 pass / 4 fail**), two watch-file cases, and the discarded WebSocket-handler regression, so it is not a passing control for those newer expectations. The pinned checkout's unchanged tests remain the target. Parallel orchestration (#485), the full worker timing failure (#482), general resource teardown, deferred imports, fake-clock semantics, other platforms, and full-suite compatibility remain outside this checkpoint.

## Native parallel test coordinator and worker pool (#485)

The native test command now activates the pinned process-pool coordinator and worker entry points instead of returning `ParallelTestCoordinatorNotImplemented`. Workers are real Home subprocesses running isolated test files. The coordinator partitions files by directory, steals work from the back of busy ranges, scales lazily, forwards test filters and runtime options, and aggregates result frames, console output, snapshots, JUnit XML, LCOV coverage, bail state, crashes, and exit accounting over the fd 3 channel. `JEST_WORKER_ID` and `BUN_TEST_WORKER_ID` remain unique per worker.

Backpressured IPC now advances an unsent offset instead of shifting the complete remaining buffer after every socket write. This keeps the pinned 68,000,000-character result-line case within its unchanged deadline while preserving the 64 MiB frame boundary and truncation marker. SIGINT and SIGTERM wake the coordinator's existing event loop before it tears down workers. The POSIX spawn adapter now maps `new_process_group` to `POSIX_SPAWN_SETPGROUP`, so terminating a worker group reaches its spawned descendants on Darwin. Current Zig signal types, allocating writers, sentinel paths, and coverage-fraction types are adapted without changing the protocol or upstream expectations.

The complete unchanged `cli/test/parallel.test.ts` passes **27 tests / 185 assertions / 1 snapshot**, including real worker identifiers, forwarding, bail, failure/crash accounting, live output, non-interleaving, JUnit and coverage merging, lazy scaling, work stealing, snapshots, the oversized result line, hostile fd 3 input, randomized replay, and coordinator signal cleanup. The original three-case reproduction is **3 pass / 24 filtered out / 24 assertions / 1 snapshot**, compared with the parked path's 0/3 result. Filtered cases are not counted as passes. Focused `home_rt` passes **1,815 tests / 19 skips / 0 failures** with **20/20 build steps**; JSC-enabled and JSC-disabled native builds pass **18/18** and **5/5** steps respectively. The execution evidence is Darwin-only; Windows/Linux runtime behavior and the complete Bun suite remain tracked by [#66](https://github.com/home-lang/home/issues/66).

## Native fake clocks and reset lifetimes (#490)

Home's mockable monotonic clock now reads the synchronized fake-clock offset. Timer deadlines, advancement, `Date.now()`, `new Date()` and `performance.now()` therefore use the same clock; internal timers can still request real time explicitly. Fractional advancement retains nanoseconds instead of truncating milliseconds. `useFakeTimers` reads and validates the actual options object, including inherited `now` getters and number/Date values, before changing clock state. The existing native Date override bridge remains authoritative.

Both `clearAllTimers()` and `useRealTimers()` now unlink fake timers under the heap lock and release their references after unlocking. Timeout/interval cancellation releases the removed heap pin, disables event-loop liveness and downgrades the JS wrapper; AbortSignal timeout cancellation releases its native reference without emitting an abort. Retained cancelled handles stay safe to inspect and cannot revive callbacks through `refresh()`.

The unchanged core fake-timer file now passes **30 tests / 83 assertions**, up from **16 pass / 14 fail / 65 assertions**. Installed Bun 1.3.14 passes the same **30 / 83** control. Running the entire upstream fake-timer directory reports **61 pass / 438 TODO / 0 fail / 115 assertions** in both runtimes. However, **14 of those reported passes are `it.failing` cases**; they and all 438 TODOs are not evidence of implemented features. That leaves 47 ordinary passing tests, including the core 30. No upstream tests or helper adapters were changed; 24 selected corpus files were verified byte-for-byte against source pin `4982b91e3702094330f3be3883354c52b8c01323`.

The new `native-fake-timers.test.mjs` checks actual Home execution, getter errors without clock mutation, nested callbacks and intervals, fractional advancement, cancelled handles, and natural exit. Repeated resets allocate 3,072 timeout/interval wrappers and 1,536 AbortSignal timeouts, with GC checks that retained wrapper counts remain bounded. It passes alongside all **21 native regression files**, plus three additional consecutive focused runs. The cached pre-change binary fails the new test because it never reads the options getter. The unchanged isolation suite remains green at **19 tests / 67 assertions**, and timers/promises passes **4 / 7**. Native build and cached rebuild pass **17/17 steps**; focused Pickier, timer-file Zig formatting and whitespace checks pass.

At this checkpoint the wider Node timer file executed 19 tests, then hung on the caught-immediate-exception fixture. The same fixture hung in the pre-change Home binary and succeeded in Bun; the original-checkout Bun control passed the full **20 tests / 31 assertions**. This was tracked in [#493](https://github.com/home-lang/home/issues/493), with unchanged workloads and external process-group deadlines. The following investigation identified an import-time spawn failure, not an immediate continuation/ordering defect. Full-suite parity, deferred imports (#491), parallel orchestration (#485), full worker timing (#482), other platforms and remaining native ownership work are still open.

## Native POSIX spawn errors and setup failure cleanup (#493)

A native stack sample traced the timer fixture hang to Node's common ESM helper reading `common.opensslCli` during import. That getter calls `spawnSync` on a missing absolute executable path, before any immediate callbacks are scheduled. Home's libc `posix_spawn` wrapper interpreted its direct positive errno return as a successful syscall and tried to watch PID 0. The wrapper now preserves the returned errno and executable path. `wait4` retains its separate -1/errno convention.

The native attribute and file-action wrappers also preserve direct errno results and propagate setup failures instead of discarding requested actions. This covers Darwin's `EBADF` at fd 10240. Temporary native objects are destroyed on every return path, and the extra-fd registration list is released on `Maybe.err` as well as Zig errors; successful spawns transfer that list into the owning process. No timer scheduling or exception-dispatch code was changed for this fix.

The unchanged immediate fixture now exits successfully, and the full unchanged Node timer file passes **20 tests / 31 assertions**. The selected child-process missing-command and invalid-fd cases pass **2 tests / 9 assertions**, with **32 filtered cases excluded**. The PATH-from-env file passes **1 / 2**. All **21 native regression files** pass, including an extension to `native-node-core-cli.test.mjs` that repeats missing-path, permission and invalid-cwd failures, rejects invalid extra-fd setup, checks descriptor counts, verifies no user microtask re-entry during `spawnSync`, and successfully spawns after failures. Isolation (**19 / 67**), core fake timers (**30 / 83**) and timers/promises (**4 / 7**) remain green. These checks comprise **28 successful commands**; standalone fixture/native commands are not added to upstream test counts. Native build and cached rebuild pass **17/17 steps**. Focused Pickier, spawn-wrapper Zig formatting and whitespace checks pass. Eight relevant upstream files, including both common helpers, match the pinned Bun checkout byte-for-byte.

Broader suites still expose separate gaps. The complete child-process file reports **30 pass / 2 fail / 1 skip / 1 TODO / 70 assertions**: extra stdio pipe arrays are rejected before the GC workload ([#495](https://github.com/home-lang/home/issues/495)), and package-script passthrough reaches a missing `run` entry path ([#497](https://github.com/home-lang/home/issues/497)). The spawnSync file reports **4 pass / 1 fail / 1 platform skip / 11 assertions** because the real native counter snapshot bridge is still parked ([#496](https://github.com/home-lang/home/issues/496)). Installed Bun 1.3.14 passes the latter two scenarios and the extra-pipe case, but fails the newer invalid-fd case itself; its complete child-process result is **31 pass / 1 fail / 1 skip / 1 TODO / 71 assertions**. No incomplete suite, expected failure, skip or TODO counts as full logical parity. Linux, Windows, PTY behavior and broader native ownership are not established by this Darwin checkpoint.

## Native extra-stdio ownership and real counter snapshots (#495, #496)

The selected Bun `node:child_process` builtin requests `socket-fd` for extra pipe slots, then gives each parent fd to a `net.Socket`. Home now parses and maps that native stdio mode. POSIX socketpairs remain owned by spawn during fallible setup and become caller-owned only immediately before the JS Subprocess is returned. This keeps error cleanup responsible for descriptors that JavaScript never received, while exit and Subprocess GC cannot close an fd already owned by a Node socket. The mode rejects indices below three and synchronous spawn, whose result cannot expose the fd. Windows maps the mode to the existing libuv pipe path, matching the selected source; Windows execution was not verified here.

`getCounters()` now calls the real invoking VM's native counter snapshot bridge. The weak stub that returned the global object is removed. Each call creates a distinct plain snapshot; mutating it cannot change the runtime. Existing native spawn paths supply the increments, with no fabricated success values. The extended native core test checks field types, snapshots, the real blocking fast-path increment, buffered-spawn behavior, and failure-path behavior. Linux can allocate memfds before the OS rejects a spawn, so the test does not incorrectly require its allocation counter to stay unchanged after such a failure. Repeated missing-executable and invalid-later-fd cases also exercise cleanup after creating extra socketpairs.

Verification on Darwin arm64:

- All **21 native regression files** pass. Together with nine selected unchanged upstream commands and the standalone immediate fixture, the regression batch completes **31 successful commands**. The final expanded native core test also passes separately.
- The complete unchanged spawnSync file improves to **5 pass / 1 Linux-only skip / 0 fail / 11 assertions**. Linux memfd behavior remains unverified, not counted as a pass.
- All three unchanged socket-fd cases pass **3 tests / 5 assertions**, including caller reads after child exit and an explicit caller close; **128 filtered cases are excluded**. A repeated focused run also passes.
- The unchanged 20-round extra-pipe GC workload passes **1 test / 1 assertion**, with **33 filtered cases excluded**. The complete child-process file improves to **31 pass / 1 fail / 1 skip / 1 TODO / 70 assertions**. Its remaining failure is package-script dispatch in [#497](https://github.com/home-lang/home/issues/497), not extra-pipe cleanup.
- Isolation remains **19 / 67**, Node timers **20 / 31**, timers/promises **4 / 7**, core fake timers **30 / 83**, missing-command/invalid-fd selection **2 / 9**, and spawn PATH **1 / 2**.
- The prior published binary fails the new counter assertions and the unchanged extra-pipe workload. Ten selected corpus files match source pin `4982b91e3702094330f3be3883354c52b8c01323` byte-for-byte. No upstream assertion, workload or deadline was changed.
- Native build and cached rebuild pass **17/17 steps**. Focused Pickier, six Zig-file format checks and scoped whitespace checks pass. Formatting copies of the remaining three changed Zig files shows only pre-existing enum-builtin migrations and one unrelated formatting block; those rewrites were left out.

Broader extra-stdio input coverage remains open in [#499](https://github.com/home-lang/home/issues/499): an empty Blob is wrongly rejected and a direct ReadableStream reaches an unreachable native branch. The same stream panic reproduces in the prior published binary. The 16-case selection aborts and is not green. Installed Bun 1.3.14 fails that newer selection itself and is not a passing control for it.

The full spawn file did not complete within a 120-second external probe bound; the older published binary also did not complete within a separate 60-second probe. Both last reported nine passing tests before the onExit workload. These are incomplete bounded runs, not proof of failure at that test's original 600-second deadline. A separate two-child onExit probe succeeds in both Home binaries and Bun; it does not replace the original workload. Full spawn coverage, Linux/Windows validation, remaining native ownership and complete Bun-suite compatibility remain outstanding under [#66](https://github.com/home-lang/home/issues/66).

## Native subprocess input ownership and stale-poll teardown (#499, #501, #502)

Extra-stdio validation now matches the selected current Bun implementation: empty Blob inputs become ignored slots, while nonempty Blob and direct/Response/Request-backed stream inputs receive the indexed JavaScript errors instead of reaching native unreachable branches. Rejected or ignored owned Blob values release their native store and metadata; caller-owned Blob objects remain usable. Parsed in-memory stdin payloads are also released when a later option or native spawn fails. Successful writer initialization explicitly transfers that ownership, and terminal stdio replacement discards the payloads it supersedes.

ArrayBuffer inputs now copy the selected byte slice before acquiring the native writer's Strong reference. Keeping a caller's wrapper alive cannot prevent mutation or transfer of its backing storage. The owned copy preserves offsets and lengths and remains valid while asynchronous writes are pending. The native core suite exercises ArrayBuffer, Uint8Array, DataView and Buffer inputs with immediate mutation and transfer/detachment followed by GC, using two MiB of input per scenario. Its repeated-rejection case mixes Blob/Response/Request extra inputs with already-parsed Blob/typed-array stdin, checking a 32 MiB post-warmup RSS-growth bound and descriptor counts. The old published binary fails that bound with roughly 160 MiB of growth; a separate old-binary snapshot probe delivers all 2,097,152 bytes mutated instead of their original value.

FilePoll now decodes Darwin kevent error-event data as an errno value, preserving the separate global syscall-return convention. Invalid error data falls back to EINVAL. ENOENT/EBADF during deregistration means the registration is already gone, so native flags are still cleared; other errors remain errors. This handling is ported across the selected Darwin/Linux/FreeBSD branches, but only Darwin execution is verified locally. The unchanged stale-fd fixture had previously reached a null unwrap and then its five-second outer timeout. The fix preserves its close/reuse, pending-read cancellation and child-cleanup workload.

Verification for this input/poll checkpoint:

- The final native binary passes **34 main regression commands**, including all **21 native regression files**. The expanded native core file passes three further runs, one with `BUN_DESTRUCT_VM_ON_EXIT=1`; the stale-fd corpus file passes three further runs as well.
- The complete unchanged spawn file passes **126 tests / 5,484 assertions / 5 existing skips**. Its original onExit workload executes all 2,000 assertions; no workload or deadline was reduced. The test process exits with status zero. Its deliberately unreferenced `sleep 999999` fixture descendant was cleaned up afterward in the owned test process group, without terminating the tested parent. The earlier short probes did not establish a test failure.
- The extra-input selection passes **16 / 24**, with **115 filtered tests excluded**. The stale-fd file passes **1 / 3**. The stream edge-case file passes **12 / 41**, with **1 TODO excluded**. The seven additional empty-input, sync-stream, stream-integration, readable-stream, streaming-input, stdin-destroy and stdin-fd-lifetime files pass **34 tests / 197 assertions**, with **3 TODOs excluded**.
- Existing isolation, timers, fake timers, counters, PATH and extra-pipe checks remain green. Thirteen selected upstream test files were verified byte-for-byte against source pin `4982b91e3702094330f3be3883354c52b8c01323`; no corpus tests or fixtures were edited.
- Final build and unchanged cached rebuild pass **17/17 steps**. Focused Pickier, the stdio/Writable Zig format checks and scoped whitespace checks pass. FilePoll retains three pre-existing enum-builtin formatter migrations; the spawn binding retains one unrelated formatting block.

One verification attempt encountered host ENOSPC errors and is not counted as passing. Only obsolete intermediate outputs in this task's isolated runtime cache were removed; the installed binary, selected control binaries and unrelated shared worktree changes were preserved. The full regression batch and repeat checks were then rerun successfully with disk space available.

The complete child-process file still reports **31 pass / 1 fail / 1 skip / 1 TODO / 70 assertions** because of package-script dispatch in [#497](https://github.com/home-lang/home/issues/497). The newly recorded terminal gap is [#503](https://github.com/home-lang/home/issues/503): Home's selected terminal integration cases report **0 pass / 3 fail / 13 filtered out**, with skeleton terminal creation/I/O methods. The pre-change Home binary fails identically. Installed Bun 1.3.14 passes only the inline-terminal case and times out on the other two, so it is not a passing control for the whole newer selection. Terminal payload replacement cleanup is not evidence that terminal support is implemented. General native ownership, other-platform execution and the complete Bun suite remain unfinished under [#66](https://github.com/home-lang/home/issues/66).

## Native terminal PTYs, controlling sessions and teardown (#503)

`Terminal.zig` now implements actual PTY allocation, reader/writer I/O, callbacks, resize, termios access, raw mode, references and disposal in place of the skeleton. The implementation follows the pinned Zig source and was checked against `terminal.rs` at `4982b91e3702094330f3be3883354c52b8c01323`. Terminal writers participate in native FilePoll dispatch. POSIX backpressure completion delivers the drain callback after buffered bytes have drained. Reader references are acquired before synchronous registration callbacks; EOF/error release happens once, after re-entrant JavaScript returns. Disposal suppresses callbacks and releases the strong wrapper reference.

Home's VM startup now calls the native process initializer once, recording inherited TTY descriptors and their original attributes, and registers stdio restoration at exit. This enables real `node:tty` process streams and fixes child `isTTY`, dimensions, raw mode and restoration behavior. PTY spawns use the native fork/exec helper and error pipe for `setsid`/`TIOCSCTTY`; ordinary spawns retain their existing path and errno handling. Standalone terminals remain reusable, while inline terminals close the parent's slave descriptor to deliver EOF when the child exits.

Each terminal owns its raw-mode snapshot, so toggling one cannot restore another's settings. Darwin's 64-bit termios flag conversion saturates before converting a rounded JavaScript number; Infinity and NaN no longer risk integer overflow. The `openpty` signature now uses the actual platform termios type, replacing the skeleton's incorrect fixed 44-byte ABI assumption.

Final Darwin verification:

| Unchanged upstream file | Passed | Assertions | Excluded |
| --- | ---: | ---: | --- |
| `terminal.test.ts` | 89 | 220 | 1 TODO |
| `terminal-spawn.test.ts` | 15 | 72 | 1 Windows-only skip |
| `terminal-platform-gaps.test.ts` | 19 | 31 | None |
| `stdin-pause-pty.test.ts` | 1 | 2, plus 1 snapshot | None |

All four files and the inspected readline child fixture are byte-identical to the source pin. Tests exercise real bytes, controlling-terminal access, Ctrl+C, SIGWINCH, SIGHUP, dimensions, terminal reuse and stdio restoration. No corpus assertions, workloads or deadlines were changed.

The new `tests/runtime/native-terminal.test.mjs` checks natural unref exit and positive ref/re-ref controls, independent raw modes, a 1,048,593-byte backpressured input whose caller buffer is overwritten, drain receiver identity, `/dev/tty` dimensions, constructor failures with zero through three descriptor slots available, 48 disposal/failed-inline-spawn cycles with overridden Blob/typed-array inputs, collectible retired wrappers with a retained positive control, and 24 close/GC callbacks during reading. The previous published binary fails its reference-liveness control. Darwin's transient PENDIN bit is excluded only from raw-mode snapshot comparison; actual terminal settings are still checked.

The final native binary passes **39 regression commands**, including all **22 native regression files**, the four files above and the complete unchanged spawn file (**126 passed / 5,484 assertions / 5 skips**). Its deliberately unreferenced sleep descendant was cleaned up after the tested parent exited normally. Three additional native terminal runs pass, including VM destruction at exit. Seven adjacent stdin suites pass **34 tests / 197 assertions**, with **3 TODOs excluded**. Native build and cached rebuild pass **17/17 steps**; focused Pickier, Terminal/spawn Zig formatting and scoped whitespace checks pass.

The complete child-process file still reports **31 passed / 1 failed / 1 skipped / 1 TODO / 70 assertions**: package-script dispatch remains tracked in [#497](https://github.com/home-lang/home/issues/497). Linux/Windows execution and cross-compilation have not been verified in this checkpoint; restored ConPTY source is not a verified Windows result. [#503](https://github.com/home-lang/home/issues/503) stays open for integration and platform verification. The complete Bun port and suite remain unfinished under [#66](https://github.com/home-lang/home/issues/66).

## Native package scripts, CLI binaries and inherited stdio (#497)

Native dispatch now recognizes runtime flags before `run`, parses argument-taking flags, and resolves named package scripts through the existing package/environment resolver. Scripts execute their actual pre/main/post commands in the package directory, with lifecycle metadata, local binary paths and escaped arguments. Only the main script receives passthrough arguments; empty arguments are explicitly quoted. Module resolution precedes PATH fallback, including extensionless TypeScript entries. Existing Home source and VM entrypoints remain separate.

The runner loads local bunfig settings and chooses the system shell from the original PATH before adding dependency binaries. Nested `bun` commands resolve to Home; `--bun` also resolves Node shebangs to Home. POSIX aliases use a persistent cache per executable, with directory ownership/mode/type and symlink-target validation. They remain usable after process exit, as required by background children and `which node` callers. The previous shared debug directory is no longer recursively deleted.

The internal synchronous-spawn import now delegates to the pinned full runtime implementation instead of maintaining a reduced second process backend. Inherited and ignored streams, concurrent buffered output, IPC descriptor adoption, detached spawning, stdin buffers, independent `argv0`, and macOS spawn-as-exec therefore share the same ownership, waiting, signal, and cleanup paths. A native parent/child regression passes fd 3 through `NODE_CHANNEL_FD` and a synchronous package-script exec, where the reduced helper returned `UnsupportedIpcDescriptor`. Focused native package, `bunx`, changed-test capture, JSC-enabled and JSC-disabled builds pass. This checkpoint executes on Darwin; detached/input behavior on Linux and Windows remains part of the broader platform work in [#66](https://github.com/home-lang/home/issues/66).

Final Darwin verification:

| Coverage | Result |
| --- | --- |
| Complete unchanged `child_process.test.ts` | 32 pass, 0 fail, 72 assertions; 1 skip and 1 TODO excluded |
| Eight adjacent CLI/bunfig/shell files | 48 pass, 0 fail, 106 assertions; 1 Windows-only skip excluded |
| Complete unchanged `spawn.test.ts` | 126 pass, 0 fail, 5,484 assertions; 5 skips excluded |
| Full regression command set | 49/49 commands, including all 23 native regression files |
| Complete unchanged `cli/install/bun-run.test.ts` | 258 pass, 33 fail, 380 assertions across 291 cases |

The broader `bun-run` file previously reported 160 pass / 131 fail on the published `8157bde43c9649afa9276af708463ed5fb28117d` binary. The final comparison resolves 98 failing cases with no newly failing test names. Its remaining loader/diagnostic, VM-option, workspace-filter and `bun x` gaps are tracked in [#508](https://github.com/home-lang/home/issues/508). The unchanged dotenv file still reports 1 pass / 8 fail / 28 assertions, reproduced on the previous binary and tracked separately in [#506](https://github.com/home-lang/home/issues/506). The `run_command` test runs from the copied corpus root: inheriting Home's repository root instead finds Home's real `dev` script, invalidating that test's missing-script assumption.

`tests/runtime/native-package-run.test.mjs` verifies native child identity, lifecycle metadata/order, shell-sensitive and empty arguments under both shells, cwd/precedence, extension resolution, failure propagation, stdin transfer, output visible before process exit, actual SIGKILL termination, persistent alias resolution and rejection of unsafe cache permissions/targets. It also passes with `BUN_DESTRUCT_VM_ON_EXIT=1`; the previous published binary fails its native dispatch control. All 11 measured CLI/child-process source files are byte-identical to pin `4982b91e3702094330f3be3883354c52b8c01323`. No corpus expectations, workloads or deadlines were changed. The complete spawn run retains the original 1,000-iteration onExit workload; owned unreferenced descendants are cleaned only after their tested parent exits.

Native build and cached rebuild pass 17/17 steps; scoped Pickier, Zig formatting and whitespace checks pass. Local evidence is retained in `zig-out/package-final-regressions.json`, `package-wide-{baseline,final}.json`, `package-wide-comparison.json`, `package-native-controls.json` and `package-corpus-integrity.json`. This checkpoint is Darwin-only; Linux/Windows execution and cross-compilation remain unverified. The implementation is integrated on `main`, so #497 is closed; platform execution is isolated in [#678](https://github.com/home-lang/home/issues/678), and the complete port remains unfinished under [#66](https://github.com/home-lang/home/issues/66).

### Current-main subprocess integration verification (2026-09-07)

The implementation commits for direct POSIX spawn/setup errors (#493), extra
stdio pipe/socket ownership (#495), package-script dispatch (#497), and
Blob/stream input ownership (#499) are all ancestors of `main`. A fresh
Darwin arm64 ReleaseFast aggregate build passes. Against that artifact, the
complete unchanged `child_process.test.ts` passes **32 runnable tests / 72
assertions / 0 failures**, preserving its real `npm-run-all` install and nested
script workload, with one Windows-only skip and one upstream TODO reported but
not counted as completed parity. The complete unchanged `spawn.test.ts` passes
**126 tests / 5,484 assertions / 0 failures**, with its five existing skips
reported and its original 1,000-iteration lifecycle workload unchanged.

The focused unchanged extra-pipe GC case passes **1 / 1** with all 20 rounds,
delays, and GC calls intact; the extra-stdio selection passes **16 / 16 / 24
assertions**. The complete Node timer file passes **20 / 20 / 31 assertions**,
and its standalone caught-immediate fixture exits successfully. No source
fixture, assertion, deadline, workload, or skip changed for this verification.
The four Darwin implementation issues are closed; [#678](https://github.com/home-lang/home/issues/678)
now owns Linux/Windows execution and any native corrections those runs expose.
Whole-suite parity remains open under [#66](https://github.com/home-lang/home/issues/66).

## Native module/eval CLI context and bunfig propagation (#506)

Native VM startup now retains the actual parsed CLI context instead of replacing it with default TransformOptions. Package lookup passes its context through when the target resolves to a module, so relative `--cwd` is applied once. File and inline-eval execution receive dotenv settings, explicit env files, preloads, defines, loaders, conditions, symlink settings and the existing runtime/resolver options. The DCE flag now reaches the transpiler. The global context used by console formatting is preserved as well.

Eval parses only leading runtime options; its source and trailing script arguments remain owned by the existing eval dispatcher. A parser-only synthetic TypeScript positional ensures bunfig loads before CLI overrides without changing the VM's `[eval]` path or `process._eval`. The previously accepted Node `--input-type` flag is registered as value-taking so later flags are not lost. This does not establish full Node input-type enforcement. Redundant manual preload/condition collection was removed, while existing comma-separated and repeated conditions remain supported.

Darwin results against published parent `06a212514bfd7f8b5a17778543642f7aeb36598d`:

| Complete unchanged upstream file | Before | After | Final assertions / exclusions |
| --- | --- | --- | --- |
| `cli/run/no-envfile.test.ts` | 1 pass / 8 fail | 9 pass / 0 fail | 36 assertions |
| `cli/run/env.test.ts` | 64 pass / 15 fail | 76 pass / 3 fail | 89 assertions; 2 skips, 2 TODOs |
| `config/bunfig/preload.test.ts` | 6 pass / 12 fail | 18 pass / 0 fail | 52 assertions, 2 snapshots; 2 skips, 1 TODO |
| `cli/console-depth.test.ts` | 3 pass / 6 fail | 9 pass / 0 fail | 25 assertions, 9 snapshots |
| `cli/install/bun-run.test.ts` | 258 pass / 33 fail | 259 pass / 32 fail | 381 assertions |

The comparisons identify 39 resolved failing test names across these files and no newly failing names. The remaining three env failures reproduce on the parent binary and are tracked in [#510](https://github.com/home-lang/home/issues/510): dotenv expansion, escaped dollar signs and same-file override boundaries. The 32 broader CLI failures remain in [#508](https://github.com/home-lang/home/issues/508). Skips and TODOs are excluded from passing counts.

All 49 runtime regression commands pass, including all 23 native files, complete spawn (**126 pass / 5,484 assertions; 5 skips**) and child-process (**32 pass / 72 assertions; 1 skip, 1 TODO**) files. The expanded native package/eval checks also pass with VM destruction enabled. They cover relative cwd, explicit env files, bunfig/CLI precedence, exactly-once preloads, script argument boundaries, custom loaders and repeated/comma-separated ESM/CommonJS conditions; the parent binary fails the new configuration controls. The spawn workload retains all 1,000 onExit iterations, and owned unreferenced descendants are cleaned only after their tested parent exits naturally.

Build and cached rebuild pass 17/17 steps. Focused Pickier, Zig formatting and scoped whitespace checks pass. All five measured upstream files and 33 preload fixtures are byte-identical to pin `4982b91e3702094330f3be3883354c52b8c01323`. Evidence is retained in `zig-out/cli-context-{baseline,build1,comparison,final-regressions,destruction,corpus-integrity,final-binary}.json` and the adjacent/wide comparison files. Older owned object files were losslessly compressed with verified hashes to recover disk space; their executable controls remain intact. This checkpoint does not establish Linux/Windows execution, platform integration or full-suite compatibility. #506 remains open for integration/platform verification; #66 remains unfinished.

## Native dotenv expansion and replacement ownership (#510)

The dotenv parser now keeps the map's initial entry count fixed. Variables inherited from the process or earlier files retain precedence and are not expanded again; later definitions within the current file replace earlier definitions. Newly added entries expand in insertion order through the existing Bun expansion algorithm, including escaped dollars and default values. This restores the selected source's boundary semantics instead of expanding all environment values indiscriminately.

Replacement values are allocated before modifying the map, so allocation failure leaves valid entries. Same-file replacements release the parser's previous allocation. A small bitmap tracks inherited slots replaced by an overriding parse: original borrowed values remain with their owners, while subsequent replacements of those slots release parser-owned allocations. This preserves Home's borrowed environment-map contract; it does not convert every map/worker environment lifetime to Rust's owning representation.

The complete unchanged `cli/run/env.test.ts` now passes **79 tests / 89 assertions**, up from **76 pass / 3 fail** on published parent `bfdb5f3188e6a6b8f0bea7070131144f5813c046`. Its **2 skips and 2 TODOs are excluded**. `no-envfile.test.ts` remains green at **9 / 36**. The unchanged upstream Node `test-util-parse-env.js` also exits successfully. These files and its dotenv fixture match source pin `4982b91e3702094330f3be3883354c52b8c01323` byte-for-byte.

The expanded native package regression checks duplicate definitions, chained/default/escaped expansion, inherited literal and empty values, explicit/repeated env files, and 512 non-expanding `util.parseEnv` calls with periodic GC. It passes in module, explicit-run and eval modes, and with VM destruction enabled; the parent binary fails the new dotenv control. Two Zig tests verify inherited/earlier-file boundaries, replacement cleanup and every allocation-failure point using the testing allocator.

Running the full Zig substrate suite exposed obsolete `.unwrap()` calls in spawn tests and a missing N-API registration dispatch in the test root. The calls now use the actual error-union API without dropping assertions. The test root forwards registration to the existing complete native N-API implementation; no placeholder implementation was added. The suite now executes **1,818 passing tests / 19 skips / 1 failure**, including both passing dotenv allocator tests. At this checkpoint, the reduced-realm stream failure and an incorrect stream-unit identity expectation remained under [#512](https://github.com/home-lang/home/issues/512), so the unit suite was **not fully green**. The initially reported native unsized-read difference was subsequently confirmed to match the exact Bun pin; see the correction below.

The final native binary passes **54 runtime regression commands**, including all 23 native files, full spawn (**126 pass / 5,484 assertions; 5 skips**) and full child-process (**32 pass / 72 assertions; 1 skip, 1 TODO**). No upstream workloads, assertions or deadlines were changed; the spawn run retains its original 1,000 onExit iterations. The full 291-case CLI file remains **259 pass / 32 fail / 381 assertions**, with no newly failing names (#508). Native build/cached build pass **17/17 steps**, and focused Pickier, Zig formatting and whitespace checks pass.

Evidence: `zig-out/dotenv-{baseline,current,comparison,final-regressions,destruction-final,corpus-integrity,final-binary}.json`, `dotenv-unit-build3.log`, `dotenv-stream-unit-controls.json`, and `package-wide-dotenv-final.json`. Verification is Darwin-only. #510 remains open for integration/platform verification, and the full port remains unfinished under #66.

## Stream contracts and router fixture isolation

The initial diagnosis in [#512](https://github.com/home-lang/home/issues/512) incorrectly treated an installed Bun/Node difference as a missing port. The exact `4982b91e3702094330f3be3883354c52b8c01323` Git object for `internal/streams/readable.ts::howMuchToRead` deliberately returns the first buffered byte chunk for an unsized read, even when paused. Home already matches that pin. No concatenation override was added to the full VM.

The reduced-realm exception had a separate cause: earlier router fixtures changed the process cwd without restoring it, so the stream unit could not resolve the upstream `common` module. Router construction now restores cwd on success or error and closes fixture directory/file handles. The existing route test asserts that cwd is unchanged. JavaScript probe failures now report their actual exception instead of discarding it.

The reduced C-API stream implementation now normalizes typed-array/DataView byte chunks to Buffers sharing their original storage, matching `internal/stream.ts::_uint8ArrayToBuffer`. Object mode preserves value identity, and `Readable.from` defaults to object mode. The corrected unit retains its real upstream `common` import and checks Buffer versus Uint8Array identity, byte offsets/content, sized reads across chunks, object-mode reads and decoded reads. The native CLI regression also checks DataView offsets, iterable identity and split UTF-8 decoding. This is limited reduced-realm coverage, not a claim that its entire stream implementation has been ported.

The complete runtime unit suite passes **1,819 tests / 19 skips / 0 failures** (1,838 total; one fuzz test discovered, not a full fuzz campaign). The final native build passes **17/17** steps. All **54 native regression commands** pass, including all 23 native regression files, full spawn (**126 pass / 5 skip / 5,484 assertions**), full child-process (**32 pass / 1 skip / 1 TODO / 72 assertions**) and dotenv (**79 pass / 2 skip / 2 TODO / 89 assertions**). The corrected unit's exact JavaScript body also returns true in the full native VM.

Both the published parent and final binary pass **246 / 252** unchanged upstream Node `test-stream*` files, with identical failing filenames/statuses and no regressions; all **63** focused readable/byte/object/decoder fixtures passed. The six remaining failures are tracked in [#513](https://github.com/home-lang/home/issues/513) (the pinned Rust Brotli decoder-code mapping) and [#514](https://github.com/home-lang/home/issues/514) (two pipeline timeouts and three missing internal-wrapper modules). Both pipeline timeouts reproduced with 45-second bounds. Native stream builtins still partly use configured external builtin literals; these results do not establish complete source ownership.

Evidence: `zig-out/stream-unit-{diagnostic,fixed}.log`, `stream-source-integrity.json`, `stream-final-{binary,regressions}.json`, `stream-exact-unit-native.json`, `stream-{all,final-all}-results.json`, `stream-final-comparison.json`, and `stream-failure-controls.json`. Verification is Darwin-only; branch integration and other platforms remain unverified. The full port remains incomplete under [#66](https://github.com/home-lang/home/issues/66).

## Brotli error mapping and HTTP/2 stream/header contracts

The exact Bun pin `4982b91e3702094330f3be3883354c52b8c01323` maps every Brotli decoder enum to `ERR__<enum name>`; Home's earlier `ERR_BROTLI_DECODER_` prefix was not compatible. Home now keeps the enum suffix's leading underscore. Six corrupt-input classes plus the truncated-input control cover synchronous, promisified callback and pipeline surfaces, followed by a successful round trip. Seven unchanged pinned Brotli Node fixtures, the unchanged stream-iterator error fixture, the native regression and the three-test reentrancy suite pass. The full unchanged `zlib.test.js` is **377 pass / 2 skip / 1 fail / 429 assertions**. Its one failure is the separately tracked async buffer lifetime defect in [#516](https://github.com/home-lang/home/issues/516), so compression parity is not complete.

The HTTP/2 parser previously discarded the stream object returned by the pinned JavaScript `streamStart` callback and sent `streamHeaders` a flat array instead of its `[rawHeaders, headersObject, sensitiveNames]` tuple. It now retains the returned stream, packs transient HPACK output for the pin's owned C++ materializer, and sends the expected tuple. The outbound path handles raw `[name, value, ...]` pairs without enumerating array indices and applies the pin's header-value, sensitivity and numeric-name rules.

Sixteen byte-identical pinned HTTP/2 header and validation fixtures pass. The unchanged `test-stream-pipeline-http2.js` exits naturally, and the real-loopback regression covers both-side pipeline cancellation, natural shutdown, duplicates, cookies, sensitive names, numeric status, set-cookie arrays, continuations, trailers, multiplexing, reset, ping and GOAWAY. It also passes with JSC exception-check validation enabled. The native source generator passes **3 tests / 111 assertions**, and the final binary contains the owned materializer symbol.

The full byte-identical stream scan improves from **246 / 252** to **248 / 252**. `test-stream-pipeline.js` still times out in its HTTP/1 case starting at line 271, and the three internal `js_stream_socket` wrapper fixtures remain unavailable; all four stay open in [#514](https://github.com/home-lang/home/issues/514). Isolated diagnostics are not counted as upstream passes. Evidence: `zig-out/stream-codec-h2-{all,zlib}-results.json`, `http2-raw-corpus-results.json`, `http2-headers-results.json`, `http2-exception-check.json`, `pipeline-blocks-results.json`, `http-pipeline-chunks-results.json`, and `stream-codec-h2-source-integrity.json`. Verification is Darwin-only, the branch is not merged to main, and [#66](https://github.com/home-lang/home/issues/66) remains incomplete.

## Native compression buffer ownership (#516)

Asynchronous Zlib, Brotli and Zstd writes now follow the selected Bun lifetime contract. Input and output views are validated before ownership changes, their backing stores are pinned against transfer and then resolved again, and generated cached fields independently keep both JavaScript views alive while native work runs. Completion releases both pins and GC roots before invoking error or write callbacks, including the case where input and output share one backing store. Rejected bounds and concurrent-write paths do not acquire pins.

Compression write-state arrays are retained as cached JavaScript values rather than raw native pointers. Sync and async completions resolve the current typed-array backing store before writing the two result words, so detaching the original `_writeState` storage cannot produce a stale write. The class schema matches source pin `4982b91e3702094330f3be3883354c52b8c01323`; the generated native binary exposes all 18 cache accessors for the three classes plus the ArrayBuffer pin/unpin bridge.

The cross-codec native regression covers transfer blocking and release, shared-storage pin balancing, validation-before-pin behavior, concurrent-write rejection, GC retention during work and collection after completion. It passes 20 consecutive runs with JSC exception checks enabled; the previous published binary fails its first input-pin assertion. The unchanged pinned bounds and re-entrancy files pass **9 / 9** and **3 / 3** tests. The complete unchanged `zlib.test.js` is now **378 pass / 2 skip / 0 fail / 434 assertions**, resolving its prior lifetime failure.

The final build passes **17/17 steps**, the runtime unit suite passes **1,819 tests / 19 skips / 0 failures**, and all **55 runtime regression commands** pass, including all **24 native regression files**, complete spawn and child-process coverage. No upstream test or fixture was edited. Evidence: `zig-out/compression-lifetime-{build-final,unit,regressions,stress,upstream-final}*` and `compression-lifetime-source-integrity.json`. Verification is Darwin-only; [#516](https://github.com/home-lang/home/issues/516) remains open for integration and other-platform verification, and the complete port remains unfinished under [#66](https://github.com/home-lang/home/issues/66).

### Stream failure baseline correction (#514)

The local Bun release executable reports `1.4.0-canary.1+4982b91e3` and reproduces the HTTP/1 pipeline timeout: its complete unchanged `test-stream-pipeline.js` exceeds a 45-second bound, and the isolated diagnostic has the same empty keep-alive response and unfinished request pipeline as Home. Node instead rejects the unframed follow-up bytes with a 400 response and closes the socket. The exact pinned uWS parser waits for more bytes while the method token has no delimiter. No Home-specific difference is established for this case; it still fails the requested full-suite goal and is not counted as passing.

The exact pin also has no `internal/js_stream_socket` or `internal/test/binding` source module, and neither appears in its `exposedInternals` map. The local release control rejects `bun:internal-for-testing` even with its feature environment variable, so that run cannot establish execution parity for the three wrapper tests. Home's missing-module failures and the unimplemented wrapper/socket behavior remain explicit in #514. Evidence: `zig-out/http1-pipeline-{lifecycle,pinned}-results.json` and `http1-wrap-flag-results.json`. These baseline findings do not resolve the four failing stream files.

## Native CLI entrypoint diagnostics (#508)

Implicit file runs and explicit `run` now share the native entrypoint preflight. It resolves extensionless and directory entries, rejects non-runnable loaders, preserves the original target spelling in missing-module/file/script errors, and emits CLI diagnostics without a VM exception footer. A valid PATH binary can still win after an unrunnable data-file resolution, and `--if-present` retains its silent-success boundary. Actual exceptions from evaluated JavaScript keep their runtime traceback and footer.

Automatic dispatch prefers an existing readable runnable file over a same-named package script, while explicit `run` prefers the script. The probe opens and fstats the file, so an unreadable `.js` file can fall through to its package script; a missing `.js` file also permits script lookup before resolving a `.ts` sibling. This read-permission edge was reproduced against the local Bun release control and is covered by the native regression on unprivileged POSIX runs. Successful VM execution now flushes the resolver/transpiler log after `onBeforeExit`, matching the selected pin's nonfatal debug-diagnostic behavior.

The complete unchanged `cli/install/bun-run.test.ts` is byte-identical to source pin `4982b91e3702094330f3be3883354c52b8c01323`:

| Checkpoint | Passing | Failing | Assertions |
| --- | ---: | ---: | ---: |
| Published parent | 259 | 32 | 381 |
| Native entrypoint diagnostics | 287 | 4 | 411 |

The comparison resolves 28 failing test names and introduces none. The expanded native package regression covers missing targets, unrunnable JSON, binary fallback, file/script precedence, loader overrides, real runtime exceptions, and both debug and quiet config behavior. It passes normally and with VM destruction plus JSC exception checks. The final build passes **17/17 steps**, runtime units pass **1,819 tests / 19 skips / 0 failures**, and all **55 regression commands** pass, including all **24 native files**, complete spawn and child-process tests. The earlier published binary fails the new missing-module diagnostic assertion. No upstream test, assertion, fixture or deadline was changed.

The four remaining bun-run failures are three native `bun x` dispatch cases ([#518](https://github.com/home-lang/home/issues/518)) and workspace-filter execution ([#519](https://github.com/home-lang/home/issues/519)). Optional config-value parsing versus Home's outer target scanner is an additional gap ([#517](https://github.com/home-lang/home/issues/517)); attached `--config=PATH` is used for the verified debug/quiet regression. These counts do not establish complete CLI or source-ownership parity. Verification used the shared Darwin checkout; unrelated compiler edits are excluded from this commit. The branch is not merged to main, and [#66](https://github.com/home-lang/home/issues/66) remains incomplete.

The final unit rebuild initially failed with `NoSpaceLeft`; its successful rerun followed cleanup of five verified obsolete task artifacts. The failed run remains recorded in `entrypoint-unit-nospace.{log,json}`.

Evidence: `zig-out/entrypoint-build5.{log,json}`, `entrypoint-unit.{log,json}`, `entrypoint-regressions.json`, `entrypoint-native-{final,destruction,parent}.json`, `package-wide-entrypoint-{baseline,final}.json`, `entrypoint-comparison.json`, `entrypoint-readable-control.json`, `entrypoint-config{,2}-control.json`, and `entrypoint-source-integrity.json`.

## Native workspace-filter execution (#519)

Native implicit runs and explicit `run` now dispatch `--filter` and `--workspaces` through the owned workspace runner before ordinary entrypoint lookup. The parsed context reaches package selection, per-package cwd/PATH, dependency and lifecycle ordering, cycle handling, package-manager rewrites, script argument escaping and exit-code propagation. Native CLI dispatch does not delegate to an installed Bun; scripts retain their own executable selection.

The runner drains already-written nonblocking stdout/stderr when process exit arrives before pipe readiness, preserving fast commands and unterminated final output before completion. Display selection honors the typed color controls before VM initialization, including forced color on POSIX pipes. Malformed-workspace warnings identify the package.json path. Signal state is atomic; SIGINT also wakes the existing event loop, whose kqueue wait otherwise retries EINTR without checking the abort flag. The handler preserves errno, and the runner forwards interruption to active scripts.

Empty arguments are explicitly quoted, as in Home's ordinary package-script path. The local Bun release control drops this argument and also hangs on the new parent-only SIGINT diagnostic; these are intentional correctness improvements beyond those pinned edge cases. No upstream assertion was changed. Expected unsafe-node-shim directory and target rejections now produce concise CLI diagnostics rather than native Zig source traces; their permission/ownership/target checks remain intact. The earlier isolated directory rejection took 28.33 seconds in DWARF symbolization and exceeded the existing native regression's 15-second command deadline.

The complete unchanged workspace suites pass **58 tests / 0 failures / 192 assertions**: `cli/run/workspaces.test.ts` is 3/3 and `cli/run/filter-workspace.test.ts` is 55/55. The published parent fails all three workspace tests and times out in the full filter file. The final unchanged `cli/install/bun-run.test.ts` run is **288 pass / 3 fail / 413 assertions**, versus an immediate published-parent rerun of **287 pass / 4 fail / 411 assertions**. The comparison resolves workspace argument preservation with no new failing test names. The remaining three cases require native bunx dispatch ([#518](https://github.com/home-lang/home/issues/518)); optional config scanning remains separate in [#517](https://github.com/home-lang/home/issues/517).

The expanded native package regression passes normally and with VM destruction plus JSC exception checks. It verifies native child identity, implicit/explicit filter forms, per-package cwd, shell-sensitive and empty arguments, missing selections/scripts, `--if-present`, repeated fast unterminated output, forced/plain display behavior and parent-only SIGINT with the child's natural exit. All three measured upstream source files are byte-identical to pin `4982b91e3702094330f3be3883354c52b8c01323`. Earlier full CLI runs had four additional SIGILL timeouts on both candidate and parent; those failed attempts remain recorded, and neither final rerun has those timeouts.

Final verification: native build **17/17 steps**, runtime units **1,819 pass / 19 skip / 0 fail** with **19/19 build steps**, and **55/55 runtime regression commands**, including all **24 native files**, complete spawn (**126 pass / 5 skips / 5,484 assertions**) and complete child-process (**32 pass / 1 skip / 1 TODO / 72 assertions**). All **31 upstream source files exercised by this regression set** match the pinned Git objects byte-for-byte. Skips and TODOs are excluded from completed parity. Scoped Pickier, changed CLI-file Zig formatting and whitespace checks pass. Verification used the shared Darwin checkout; unrelated compiler changes are excluded. Linux/Windows execution and branch integration remain unverified, #519 stays open for those boundaries, and the full port under [#66](https://github.com/home-lang/home/issues/66) remains incomplete.

Evidence: `zig-out/filter-build9.{log,json}`, `filter-build9-binary.json`, `filter-unit.{log,json}`, `filter-regressions.json`, `filter-native-{final9,destruction}.json`, `filter-corpus-final9.json`, `package-wide-filter-{parent-final9,final9}.json`, `filter-comparison-final9.json`, and `filter-source-integrity-final9.json`. Earlier build failures, invalid/empty artifacts, cancellations, disk exhaustion and diagnostic failures remain in the preceding `filter-build*`, `filter-native-*`, `filter-only-diagnostic.json` and `filter-noempty-diagnostic.json` records; none are counted as passing runs.

## Native bunx and package installation (#518)

Strict native `x`/`exec`, bunx/homex aliases, and `add`/`i`/`install` now use Home-owned CLI, dependency resolution and installation code. Copied bunx executables re-enter native `add` for missing packages instead of recursively executing bunx. Leading `--bun x` dispatch preserves script argument boundaries. Package runs share CLI initialization for logging, timing and main-thread state. The non-native Pantry/Bun compatibility paths are unchanged and are not used as evidence here.

The installer now reaches real registry manifests, tarball extraction, dependency traversal, bin linking, cache execution and lifecycle scripts. The legacy Wyhash11 implementation is restored where the pin requires it; the retained lockfile hash assertion exposed the wrong hash for an unnamed root package and was not removed. Installer I/O, patch subprocesses, YAML strings and bin-name iteration use current owned APIs. `add --analyze` and `install --analyze` use the actual parser/linker/import traversal without entering unrelated application-artifact generation. Native application builds are not implied complete.

Pinned Rust security checks are retained: unsafe writable/symlinked cache roots are rejected, bin selections are validated, and saved registry tokens cannot follow an environment override to another host or an HTTPS downgrade. Synthetic-credential tests verify both denial and same-origin retention without exposing the user's saved token. Runtime auto-install also starts the real HTTP thread; its former facade was a no-op and caused Angular's local-CLI probe to busy-wait until the original 300,000 ms test deadline. The unchanged Angular case now completes with automatic installation enabled.

At source pin `4982b91e3702094330f3be3883354c52b8c01323`, the entire unchanged `bun-run.test.ts` passes **291 tests / 0 failures / 416 assertions**, resolving the three remaining `npx`, `pnpm dlx` and `pnpx` cases from the published **288/3** parent. The entire unchanged bunx file passes **33 tests / 1 Windows-only skip / 0 failures / 161 assertions** on Darwin with an isolated PATH containing hard links named `node` and `bun` to the exact Home candidate plus system utilities. No installed Node/Bun runtime handles those JavaScript children. The candidate SHA-256 is `b57fad4dfb9c8cf03a79da23f782e3bf18c3d1d7539df9036b8b1fd73b90b852`.

Execution conditions matter: the ordinary PATH run is **32 pass / 1 skip / 1 fail / 159 assertions**, because an installed `claude` command prevents the alias test from contacting its mock registry. The pinned Bun release reproduces that failure and passes the isolated alias control. An initial Home-only symlink PATH run instead fails one older cowsay/yargs help assertion because the real executable basename is `home-debug`; hard links preserve the actual `node`/`bun` invocation basename without altering runtime values or package source. These failed runs remain recorded, not relabeled as passes. The Windows skip is not completed parity.

The native local-registry fixture passes normally and with VM destruction/JSC exception checks. It covers exact child identity, argument bytes, real dependent-package installation, cached/no-install execution, copied aliases, cache-root safety, both analyzer commands, erased type-only/builtin imports, registry credential boundaries, and successful/missing runtime auto-install. The unchanged upstream analyzer test passes **1 test / 18 assertions**. The complete workspace suites retain **58/58 tests / 192 assertions**.

Final verification: native build **17/17 steps**, runtime units **1,820 pass / 19 skips / 0 failures** with **19/19 build steps**, and **56/56 runtime regression commands**, including all **25 native files**, full spawn (**126 pass / 5 skips / 5,484 assertions**) and full child-process (**32 pass / 1 skip / 1 TODO / 72 assertions**). Skips and TODOs remain outside completed parity.

All **33 measured upstream source files** match the pin byte-for-byte. The unchanged bunx suite regenerates its tracked multi-tool tarball; generated bytes were archived, normalized file contents verified equal, and the pinned fixture restored. No upstream assertion, workload or deadline was changed. Scoped Pickier, changed Zig-file formatting and whitespace checks pass. Verification uses the shared Darwin checkout; unrelated compiler edits are excluded. Linux/Windows execution, branch integration, other installer features and full source ownership remain unverified. #518, #508 and #66 remain open; optional config scanning is separate in #517. The complete Bun port is not finished.

Evidence: `zig-out/bunx-build21.{log,json}`, `bunx-build21-{binary,source-snapshot}.json`, `bunx-native-{candidate21,destruction}.json`, `bunx-corpus-{candidate21-full,candidate21-isolated-full,candidate21-native-hardlinks}.json`, `bunx-corpus-release-control-{alias20,isolated-alias21}.json`, `bunx-node-alias21.json`, `bunx-upstream-analyze21.json`, `package-wide-bunx-candidate21.json`, `bunx-bun-run-comparison21.json`, `filter-corpus-bunx21.json`, `bunx-unit21.{log,json}`, `bunx-regression21s.json`, `bunx-source-integrity21.json`, and `bunx-generated-fixture-audit21.json`. Earlier build failures, disk exhaustion, the retained hash panic and the five-minute Angular timeout are preserved in the preceding bunx records; none count as successful verification.

## Native optional-config and argument boundaries (#517)

The outer native dispatcher now shares the parser's separate-token consumption rules: required and repeated flag values consume the next token; optional values do not. Bare `--config`/`-c` preserve the following entrypoint, while only attached `--config=PATH` selects another config. The pinned short optional form `-c=PATH` continues to use the default config. Implicit dispatch respects `--`, including filenames beginning with `-`; eval scanning stops there and at a selected entrypoint. A bare config flag parses its context and displays native CLI help. This changes dispatch, not the underlying clap implementation.

All **21 controlled argument-boundary cases** match the pinned Bun release on exit status, entry/argument selection and config diagnostic behavior. Help is compared as help behavior, not byte-identical formatting. The expanded existing native package regression verifies exact Home child identity, implicit/explicit runs, attached/separate/absent values, leading config before `run`/eval, `--`, and literal arguments after the entrypoint. It passes normally and with VM destruction/JSC exception checks; the published parent fails the new entry-selection assertion. An initial regression assertion incorrectly expected a debug diagnostic for explicit `run --`; it was corrected against the pinned control, with failed attempts retained. No upstream assertion was edited.

Complete unchanged suites retain **291/291 bun-run tests / 416 assertions**, **33 bunx passes / 1 Windows-only skip / 0 failures / 161 assertions** with the previously documented native hard-link PATH, and **58/58 workspace tests / 192 assertions**. The complete unchanged eval suite passes **33 tests / 0 failures / 70 assertions** in both Home and pinned Bun. Its declared React dependency was initially absent: Home installed React 18.3.1 into a task-owned directory, then an owned symlink fulfilled the manifest's local dependency path. The pre-existing empty corpus React directory and all upstream sources were left intact. Missing-dependency failures and the unsuitable earlier NODE_PATH control remain recorded.

The broader unchanged tsconfig-override file still fails **1 of 6 tests** in both published Home and this candidate (**5 passes / 14 assertions**); pinned Bun passes **6/6 / 17 assertions**. A registry auto-install 404 replaces the expected missing-module diagnostic. This pre-existing resolver gap is tracked in [#525](https://github.com/home-lang/home/issues/525), not counted as a config success. One transient candidate pass does not establish stable parity.

All **56/56 runtime regression commands** pass, including all **25 native files**, full spawn (**126 pass / 5 skips / 5,484 assertions**) and full child-process (**32 pass / 1 skip / 1 TODO / 72 assertions**). Skips and TODOs are not completed parity. Native build: **17/17 steps**. Runtime units: **1,820 pass / 19 skips / 0 failures**, **19/19 build steps**. All **35 measured upstream source files** are byte-identical to pin `4982b91e3702094330f3be3883354c52b8c01323`; the regenerated bunx tarball was archived, normalized contents checked, and pinned bytes restored. Scoped Pickier, Zig formatting and whitespace checks pass. Shared Darwin checkout only; unrelated compiler edits are excluded. Platform verification, exact help rendering, branch integration and full CLI/runtime/source parity remain open. #66 is incomplete.

Evidence: `zig-out/config-build{1,2}.{log,json}`, `config-build1-binary.json`, `config-build2-source-snapshot.json`, `config-boundary-{parent-control,candidate1}.json`, `config-native-{parent,candidate1-corrected,destruction}.json`, `config-unit1.{log,json}`, `config-regression1s.json`, `package-wide-config-candidate1.json`, `filter-corpus-config-candidate1.json`, `bunx-corpus-config-candidate1.json`, `config-wide-{parent,candidate1,release-control}-declared-deps.json`, `config-react-{install,link}.json`, `config-source-integrity1.json`, and `config-generated-fixture-audit1.json`.

## Native resolver diagnostics and fallible installer initialization (#525)

Runtime resolution now uses typed resolver metadata or the canonical missing-module formatter; a generic installer GET/404 log no longer replaces the public error message. Scoped and unscoped package failures preserve the different CommonJS and ESM error codes. The existing local-registry fixture verifies actual 404 requests, exact native child identity, require/require.resolve/import.meta.resolveSync errors, and empty stderr after caught failures.

The unreadable-cwd boundary required the real pinned initialization contract, not a VM-side reconstruction. The native readable-file fast path now runs before package cwd scanning, while custom loader cases retain full preflight. Runtime package-manager initialization validates directory-cache errors before singleton allocation, returns errors through the existing once wrapper, and retains failure for later calls. Resolver/transpiler accessors propagate the result and attach typed resolver metadata; the VM's generic cwd/log fallback is removed. Pending-task callbacks retain their successful-initialization invariant. The test-only lockfile binding also returns a JavaScript error on initialization failure.

The complete unchanged tsconfig-override file advances from the published parent's **5 pass / 1 fail / 14 assertions** to **6 pass / 0 fail / 17 assertions**. The complete unchanged resolver file advances from **38 pass / 1 fail / 1 error** to **39 pass / 2 skips / 1 TODO / 0 failures / 59 assertions**, matching the pinned Bun control; its spawned resolver file has **9 passes / 1 TODO / 41 assertions**. The original unreadable-cwd test now passes within its unchanged 5,000 ms deadline. Four additional implicit/explicit and absolute/relative entry controls match pinned Bun's caught directory error. The expanded native fixture repeats initialization failure three times in each scenario without contacting the registry.

The resolver suite's declared reflect-metadata 0.2.2 and tsyringe 4.8.0 dependencies were installed using Home into the same task-owned dependency directory used for eval verification, then linked through the corpus ancestor node_modules. Existing empty corpus dependency directories and upstream sources were left intact. Initial missing-dependency failures, the original cwd startup timeout, the intermediate inactive-union panic and all diagnostic attempts are retained.

A separate local HTTP/1.0 registry that closes each 404 response still exposes a **pre-existing pending-task assertion**, tracked in [#526](https://github.com/home-lang/home/issues/526). Published Home and the final candidate print caught errors before aborting; pinned Bun exits successfully. The final transport matrix passes both connection-closing and keep-alive responses with Content-Length, isolating the failure to EOF-delimited bodies. The passing Bun.serve registry fixture is not evidence that this different transport case is fixed. The task-count assertion remains intact. The complete installer and full Bun suite are not passing.

The unchanged bun-run suite retains **291/291 tests / 416 assertions**, bunx retains **33 passes / 1 Windows-only skip / 0 failures / 161 assertions** with the documented Home hard-link PATH, workspaces retain **58/58 / 192 assertions**, and eval retains **33/33 / 70 assertions**. All 21 prior config-boundary controls still match pinned Bun. The expanded native registry fixture passes normally and with VM destruction/JSC exception checks. All **37 measured upstream sources** match the exact pin; regenerated bunx fixture contents were verified and pinned bytes restored. All **56/56 runtime regression commands** pass, including **25 native files**, full spawn (**126 passes / 5 skips / 5,484 assertions**) and full child-process (**32 passes / 1 skip / 1 TODO / 72 assertions**). Skips and TODOs are not completed parity. Native build **17/17 steps** and runtime units **1,820 pass / 19 skips / 0 failures**, **19/19 build steps**. Scoped Pickier and Zig formatting pass. Shared Darwin checkout only; unrelated compiler edits are excluded. Platform verification, branch integration and full source/runtime ownership remain unverified; #66 is incomplete.

Evidence: `zig-out/resolve-build3.{log,json}`, `resolve-build3-{binary,source-snapshot}.json`, `resolve-native-{parent-esm,candidate3,destruction}.json`, `resolve-wide-{parent-declared-deps,release-declared-deps,candidate3}.json`, `resolve-cwd-{release-control,candidate3}.json`, `resolve-fallible-init-pin.json`, `resolve-transport-matrix3.json`, `resolve-dependencies.json`, `package-wide-resolve-candidate3.json`, `bunx-corpus-resolve-candidate3.json`, `filter-corpus-resolve-candidate3.json`, `config-wide-resolve-candidate3.json`, `resolve-source-integrity3.json`, and `resolve-generated-fixture-audit3.json`.

## EOF completion and decompression boundaries (#526, #527, #528)

Buffered HTTP consumers now receive completion only at EOF for responses without Content-Length. Incremental decoding remains active; partial notifications require the caller's streaming signal. This prevents half-manifest parsing and duplicate installer task publication without changing pending-task assertions or counters. The expanded native registry fixture exercises actual fragmented 404s, cold package installation, exact Home child identity and a streaming handshake that withholds the tail until the first chunk has been consumed.

That successful-install probe also exposed a libarchive initialization ordering bug: setting format options clears the selected format, re-entering a format bidder that cannot resume on an incomplete first header. TarballStream now registers tar, applies options, then selects tar before opening. Streaming extraction remains enabled. This is a logical repair established from the linked external vendor source, not a claim that the pinned Rust implementation already contains this ordering fix. Temporary tracing was removed. The published parent fails the new native fixture with an incomplete JSON manifest; the first HTTP candidate then fails archive opening; the final candidate passes normally, with VM destruction/JSC exception checks, and in the full regression run. The original Python EOF-404 parent SIGABRT is separately preserved. All three final EOF/Content-Length/keep-alive transport controls exit successfully with empty stderr, six caught errors and exactly two unauthenticated registry requests.

The pinned HTTP decompression contract removes Home's arbitrary 1 GiB output cap and treats a compressed response with zero received body bytes as empty. A started but truncated stream still fails, including an empty final chunk. Buffered installer tarballs instead have the pin's explicit **2 GiB decompressed-output limit**. The zlib reader now clamps produced output to the remaining budget rather than rejecting spare allocation capacity, and the installer releases its reader on success and failure. Unit tests cover exact/small limits with both fresh and over-allocated buffers, empty compressed bodies across codecs, and truncated gzip EOF. The six consulted Rust source files match pin `4982b91e3702094330f3be3883354c52b8c01323`; external libarchive source provenance is recorded separately.

| Complete unchanged corpus file | Published parent | Final native Home | Pinned Bun control |
| --- | --- | --- | --- |
| fetch-gzip | 22 pass / 2 fail | 24 pass / 0 fail / 43 assertions | 24 pass / 0 fail / 43 assertions |
| streaming-extract | 5 pass / 1 fail | 6 pass / 0 fail / 180 assertions | 6 pass / 0 fail / 180 assertions |

The original 1,025 MiB HTTP response and 2.25 GiB installer payload were not reduced; deadlines and assertions are unchanged. Four further complete fetch files pass: streaming **110 passes / 5 TODOs**, chunked trailing **23/23**, connection headers **10/10**, and body-stream excess **4/4**. Streaming assertion counts vary with chunk boundaries; the final run has 436 and the control 446, with no failing assertions. The complete zlib file retains **378 passes / 2 skips / 434 assertions**, plus bounds **9/9** and reentrancy **3/3**.

Retained full CLI coverage: bun-run **291/291 / 416 assertions**, bunx **33 passes / 1 Windows-only skip / 161 assertions** using the documented native hard-link PATH, workspaces **58/58 / 192 assertions**, eval **33/33 / 70 assertions**, tsconfig **6/6 / 17 assertions**, and resolver **39 passes / 2 skips / 1 TODO / 59 assertions** plus its spawned **9 passes / 1 TODO / 41 assertions**. All **21 config controls** still match. Native build **17/17 steps**; runtime units **1,824 passes / 19 skips / 0 failures**, **19/19 steps**; runtime regression commands **56/56**, including **25 native files**, full spawn **126 passes / 5 skips / 5,484 assertions** and full child-process **32 passes / 1 skip / 1 TODO / 72 assertions**.

All **46 measured upstream test sources** match the exact pin. The generated bunx tarball was archived, normalized contents verified equal, and pinned bytes restored. Scoped Pickier, Zig formatting and whitespace checks pass. The final native executable SHA-256 is `bc89ff0feb858524d5456a2b17036dd6e498c30ca1e80d55a7324cf5490693a0`. Verification uses the shared Darwin checkout; unrelated compiler work is excluded. These fixes do not establish Linux/Windows behavior, branch integration, all installer paths, skipped/TODO functionality, or full source ownership. #526–#528 retain platform/integration verification; **the full port and 100% logical Bun-suite compatibility under #66 remain incomplete**.

Evidence: `zig-out/eof-build4.{log,json}`, `eof-build4-{binary,source-snapshot}.json`, `eof-unit4.{log,json}`, `eof-regression4s.json`, `eof-native-{parent,candidate1,candidate2-trace,candidate3,final4,destruction}.json`, `eof-fetch-{parent,candidate1,release-control,final4}.json`, `eof-extract-{parent,release-control,final4}.json`, `resolve-404-eof-{parent,candidate1}.json`, `resolve-404-eof-final4-{close-eof,close-length,keepalive-length}.json`, `eof-zlib-final4.json`, `package-wide-eof-final4.json`, `bunx-corpus-eof-final4.json`, `filter-corpus-eof-final4.json`, `config-wide-eof-final4.json`, `resolve-wide-eof-final4.json`, `config-boundary-eof-final4.json`, `eof-source-integrity4.json`, `eof-implementation-pin.json`, and `eof-generated-fixture-audit4.json`. Earlier failures remain recorded and are not counted as successful runs.

## Active-upload abort settlement and body-matrix audit (#529, #530)

`FetchTasklet.onBodyReceived` now treats failure as terminal for both upload and response. It materializes the shared cancellation reason, transfers the error to a buffered response body, and only then re-reads and cancels the upload sink, whose synchronous JavaScript callback may re-enter the tasklet. Error ownership and cleanup follow the exact pinned Rust implementation. The former early return after sink cancellation left `arrayBuffer()` and `text()` pending indefinitely.

The entire unchanged `fetch-abort-stream-body.test.ts` advances from **1 pass / 1 fail / 5 assertions** to **2 passes / 0 failures / 6 assertions**, matching pinned Bun. Its original 2,500 ms timeout sentinel and 50-cancellation workload are unchanged. The complete queued-abort case remains **1/1 / 3 assertions**. The new native regression checks **24 abort scenarios**: five buffered consumers plus a stream reader, default and exact custom reasons, repeated rounds, one cancellation callback, abort/GC/fetch reentry from that callback, recovery requests and natural process exit. The published parent fails its three-second settlement bound. The final candidate passes normally, with VM destruction/JSC exception checks, and in the complete native regression run.

Five complete unchanged body files pass in both Home and pinned Bun: body-clone **25/25 / 69 assertions**, async iterator **2/2 / 4**, mixin errors **2/2 / 6**, stream fast path **18/18 / 32**, and body **346 passes / 4 skips / 604 assertions**, including the original string-lifetime workloads. All five previously checked fetch files retain their passes, including gzip **24/24 / 43 assertions**. Native build **17/17 steps**, units **1,824 passes / 19 skips / 0 failures** (**19/19 steps**), and runtime regression commands **57/57**, including all **26 native files**. Full spawn remains **126 passes / 5 skips / 5,484 assertions**; full child-process **32 passes / 1 skip / 1 TODO / 72 assertions**.

The broader audit contradicts the tracker's historical HTTP/3 completion claim. The complete unchanged 9,086-case body-stream file is **4,883 pass / 4,203 fail / 2 between-test errors** in the published parent and **4,883 pass / 4,203 fail / 10 errors** in this candidate; both have **72,378 assertions** and identical emitted failing test-name counts. All failures are in the HTTP/3 matrix. Both runs contain original five-second case timeouts followed by HTTP3StreamReset errors; the additional candidate errors are retained, not dismissed or counted as passes. The pinned release passes **9,086/9,086 / 135,984 assertions**. Thus no passing full-file or whole-HTTP/3 regression claim is made.

The published parent's complete HTTP/3 client/adversarial files fail **6 pass / 46 fail / 11 assertions** and **5 pass / 22 fail / 5 assertions**; pinned Bun passes **52/52 / 241** and **27/27 / 163**. A four-way loopback control isolates the failing side before JavaScript dispatch: Home and Bun clients both fail against Home's HTTP/3-only server, whose handler is never reached; both clients receive the exact 200 response from Bun's HTTP/3-only server. Protocol selection is explicit; no TCP fallback is allowed. The Home server's native dispatch path is the next investigation in [#530](https://github.com/home-lang/home/issues/530). #66's checked HTTP/3/body-stream entries have been corrected to reflect this evidence. No speculative HTTP/3 code change is included here.

Response API snapshot testing has a separate layout boundary: the unchanged file fails only its hard-coded `test/js/...` path in the flattened Home corpus, in both runtimes. Running the original pinned file from the Bun repository root with the exact Home candidate passes **14/14 / 41 assertions**, without editing the snapshot. The native header/argument files also pass: headers **94/94**, headers-case **3/3**, undici headers **51/51**, fetch arguments **47/47**, and fetch headers **6/6**. The release control cannot load `bun:internal-for-testing` for the first header file, so no passing release comparison is claimed for it.

All **64 measured upstream test/fixture sources** match pin `4982b91e3702094330f3be3883354c52b8c01323`. No upstream assertion, workload or deadline was changed. Scoped Pickier, Zig formatting and whitespace checks pass. The candidate executable SHA-256 is `e9949c03f505cdc87fa513b956e3bae5d81c31b4fab0d8b56fdf3f3ba411dec1`. Verification uses the shared Darwin checkout; unrelated compiler changes are excluded. Platform and integration checks remain open in #529; HTTP/3 is explicitly failing in #530. Skips/TODOs, full source ownership and **100% logical Bun-suite compatibility remain incomplete**.

Evidence: `zig-out/body-build1.{log,json}`, `body-build1-{binary,source-snapshot}.json`, `body-abort-{parent1,release1,candidate1}.json`, `body-abort-pin1.json`, `body-native-{parent1,candidate1,destruction}.json`, `body-unit1.{log,json}`, `body-regression1s.json`, `body-corpus-{parent1,release1,candidate1}.json`, `body-matrix-comparison1.json`, `body-h3-{parent1,release1}.json`, `body-h3-cross1.json`, `body-api-{parent1,release1,candidate1}.json`, `body-response-original-checkout1.json`, `eof-fetch-body-candidate1.json`, and `body-source-integrity-final1.json`. Full stdout/stderr, unsuccessful controls and timed-out cases remain recorded.

## TLS ABI and multiplexed response progress (#530–#533)

The HTTP/3 server reset was a TLS options ABI mismatch. `BunSocketContextOptions` omitted the pinned C interface's `ssl_min_version` and `ssl_max_version` fields, shifting later values when passed by value. LLDB confirmed UDP reception, certificate lookup and ALPN selection, but no accepted connection or JavaScript request. At the C boundary, the old binary supplied `request_cert = 600` and `reject_unauthorized = 3`. The two fields are restored in ABI order and included in the context digest, matching the pinned Rust mirror. User-facing TLS version-option plumbing remains separate unfinished work in [#532](https://github.com/home-lang/home/issues/532).

HTTP/3 now refuses per-request TLS settings it cannot honor, including enforced `checkServerIdentity`, and excludes them from automatic Alt-Svc upgrade. This follows the pinned transport eligibility checks instead of silently dropping trust options. Multiplexed response delivery also publishes buffered progress before the reader's streaming signal reaches the HTTP thread; otherwise a duplex upload waiting for the first response chunk deadlocks. HTTP/1 buffered EOF completion still waits for EOF. The existing unit test now covers HTTP/1, HTTP/2 and HTTP/3 with and without the streaming signal, plus fixed Content-Length completion.

| Complete unchanged file | Earlier published Home control | Final native Home | Pinned Bun |
| --- | --- | --- | --- |
| body-stream | 4,883 pass / 4,203 fail / 10 errors | **9,086 pass / 0 fail / 135,984 assertions** | 9,086/9,086 / 135,984 |
| fetch-http3-client | 6 pass / 46 fail | **50 pass / 2 fail / 235 assertions** | 52/52 / 241 |
| fetch-http3-adversarial | 5 pass / 22 fail | **27/27 / 163 assertions** | 27/27 / 163 |
| fetch-http2-client | 7 pass / 53 fail | **58 pass / 2 fail / 2 errors / 185 assertions** | 60/60 / 197 |
| fetch-http2-adversarial | 2 pass / 13 fail | **13 pass / 2 fail / 29 assertions** | 15/15 / 33 |
| bun-serve-ssl | 12 pass / 4 fail | **16/16 / 32 assertions** | 16/16 / 32 |

The historical HTTP/3 client/adversarial controls use `90ced0ed6`; the body, HTTP/2 and TLS controls use `fb161314a`. The final body matrix is independently green in both the ABI-only candidate and the final rebuilt binary, without excluding HTTP/3, reducing payloads or extending original deadlines. Four-way Home/Bun loopback controls now all return the exact 200 response with explicit HTTP/3 selection and UDP-only servers. These cross-process diagnostic servers are deliberately stopped after the client check, not counted as natural-exit tests.

The new native regression checks HTTP/1 and HTTP/3 with default, optional and required client-certificate settings; server-certificate rejection; unsupported custom CA, client certificate, server-name and enforced identity callbacks; first-chunk-gated duplex upload; recovery requests; and natural exit. Its final version passes normally and with VM destruction/JSC exception checks. The published parent fails. An initial invalid protocol spelling and a later callback expectation with verification disabled were corrected in this new fixture; unsuccessful attempts remain recorded. No upstream tests were edited.

At this earlier checkpoint, remaining failures were explicit. [#531](https://github.com/home-lang/home/issues/531) tracks request compression: the full compression file remains **4 pass / 28 fail / 2 errors / 35 assertions** versus pinned Bun **32/32 / 78**, and compression is the only remaining HTTP/3 client failure. [#533](https://github.com/home-lang/home/issues/533) tracks HTTP/2 verification-host session isolation and invalid response-header names. [#532](https://github.com/home-lang/home/issues/532) tracks native TLS context/CA ownership and version options: the context file remains **3 pass / 4 fail / 25 assertions** versus Bun **7/7 / 28**; the cache file remains **4 pass / 5 fail / 9 assertions**, while the release control cannot import its debug-only internal binding. That unavailable control is not a pass. The argument-validation file remains **5/5 / 13 assertions**.

Native build **17/17 steps** and the isolated runtime-unit retry **1,824 passes / 19 skips / 0 failures**, **19/19 steps**, pass. An earlier unit run exhausted disk and could not write its result; its empty log/result failure is invalid evidence, not a successful build. Only obsolete objects in this task's cache were removed after verifying and preserving their executables. The initial regression run had a spawn timeout and the new fixture's incorrect callback expectation; the initial streaming-fetch run had four original five-second timeouts. These failed runs remain separate from subsequent verification. The complete sequential rerun passes **58/58 regression commands**, including all **27 native files**, full spawn **126 passes / 5 skips / 5,484 assertions** and full child-process **32 passes / 1 skip / 1 TODO / 72 assertions**. The complete five-file sequential fetch rerun also passes: gzip **24/24 / 43 assertions**, streaming **110 passes / 5 TODOs / 0 failures**, chunked trailing **23/23**, connection headers **10/10**, and body-stream excess **4/4**. The original 1,025 MiB gzip workload and all case deadlines are unchanged. Both abort files retain their passes.

All **72 measured upstream test/harness sources** and **six consulted implementation sources** match pin `4982b91e3702094330f3be3883354c52b8c01323`. Scoped Pickier, Zig formatting and whitespace checks pass. The final native executable SHA-256 is `039a30eee0d7ef2098b92898a1b9962cd3a1ebf5631a9fc037cd98df1e09202c`. Verification uses the shared Darwin checkout; unrelated compiler work is excluded. Other platforms, branch integration, skipped/TODO behavior and full source ownership remain unverified. #530 stays open for remaining HTTP/3 and platform work; **#66 and 100% logical Bun-suite compatibility remain incomplete**.

### Native HTTP/2 response validation and verification-host isolation

Follow-up [#533](https://github.com/home-lang/home/issues/533) ports two missing contracts from the same pinned Bun source. Idle HTTP/2 sessions now preserve their Host-override hash when transferred to the keep-alive pool; active and pending sessions already included that discriminator. Response names must be nonempty lowercase HTTP tokens, with connection-specific fields rejected. Validation still consumes the complete HPACK block before rejecting a stream, preserving the shared dynamic table for later requests.

The new native HTTP/2 fetch regression checks pending, active and idle session isolation, same-host reuse with case/port normalization, ten malformed header names, protocol resets, dynamic-table references created after a rejected field, and the decoder's separate empty-name compression error. It passes normally, with VM destruction/JSC exception checks, and in the full regression run. A control with only the executable-identity assertion and harness import adapted passes in pinned Bun; the published Home parent fails the idle-session isolation check. A runtime unit checks all 256 possible header-name bytes.

| Complete unchanged upstream file | Published parent | Native candidate | Pinned Bun |
| --- | --- | --- | --- |
| HTTP/2 adversarial | 13 pass / 2 fail / 29 assertions | 15 pass / 0 fail / 33 assertions | 15 pass / 0 fail / 33 assertions |
| HTTP/2 lifetime | Not rerun | 7 pass / 0 fail / 21 assertions | 7 pass / 0 fail / 21 assertions |
| HTTP/2 client | 58 pass / 2 fail / 2 errors (prior checkpoint) | 58 pass / 2 fail / 2 errors / 185 assertions | 60 pass / 0 fail / 197 assertions |
| HTTP/3 adversarial | 27 pass (prior checkpoint) | 27 pass / 0 fail / 163 assertions | 27 pass / 0 fail / 163 assertions |
| HTTP/3 client | 50 pass / 2 fail (prior checkpoint) | 50 pass / 2 fail / 235 assertions | 52 pass / 0 fail / 241 assertions |

Lifetime tests retain all seven scenarios and the original 200-request workloads. At this earlier checkpoint, remaining HTTP/2 and HTTP/3 client failures are request compression ([#531](https://github.com/home-lang/home/issues/531)); their original deadlines remain unchanged. Two newly exercised CONNECT-proxy files panic in both parent and candidate, while pinned Bun passes both. The shared `HTTPClient.onWritable` assertion and the still-unexercised SSLConfig race workload are tracked separately in [#535](https://github.com/home-lang/home/issues/535), linked to [#532](https://github.com/home-lang/home/issues/532).

The complete unchanged body-stream matrix also passes **9,086/9,086 / 135,984 assertions** (`h2-body-stream-final4.json`). Native build passes **17/17 steps**, runtime units **1,825 pass / 19 skip / 0 fail** (**19/19 steps**), and sequential runtime regressions **59/59**, including all **28 native files**, full spawn (**126 passes / 5 skips / 5,484 assertions**) and full child-process (**32 passes / 1 skip / 1 TODO / 72 assertions**). Skips and TODOs are not completed parity. An initial matrix runner failed during post-exit process-group cleanup; its logs are retained and the entire matrix was rerun successfully as a runner, with the actual test failures above preserved. Early native-fixture expectation errors are retained as failed attempts, not test passes.

Evidence: `zig-out/h2-build2-binary.json`, `h2-unit1.{json,log}`, `h2-regression1s.json`, `h2-matrix-{parent3,final3,release3}.json`, `h2-native-{final4,destruction4,control3}.json`, `h2-source-integrity.json` and `h2-source-snapshot.json`. **40 measured upstream test/harness/fixture sources** and **six consulted implementations** match the pin byte-for-byte. Scoped Pickier, Zig formatting and whitespace checks pass. Native executable SHA-256: `bb9767dfbc0b6a729b92b7693a288e79c28c6910c370c5c73a770ca472aacd97`. Verification remains Darwin-only, with pinned C/C++/JSC dependencies and no Rust archive. Other platforms, branch integration, full source ownership and **100% logical Bun-suite compatibility under #66 remain incomplete**.

### Native request compression and CONNECT envelope ownership

The native `fetch({ compress })` path is now ported from Bun `4982b91e3702094330f3be3883354c52b8c01323` ([#531](https://github.com/home-lang/home/issues/531)). It accepts boolean, encoding and object forms, validates encoding-specific levels, and supports gzip, zlib-wrapped deflate, Brotli and zstd. Buffered and file bodies are compressed on the HTTP thread; explicit Content-Encoding, empty/streaming bodies and signed S3 destinations opt out. This does not establish S3 subsystem parity. Small bodies use shared scratch and a cached libdeflate compressor; larger gzip/deflate bodies use streaming zlib with bounded input chunks and incremental output growth. Unsent shared bytes are copied before yielding; HTTP/2, HTTP/3 and TLS-tunnel writes retain owned compressed storage. Framing uses the compressed length, while redirects and retries retain the original input. File reads close both newly opened and duplicated descriptors after reading, while sendfile retains its transferred ownership; caller-owned descriptors remain open.

Two missing CONNECT contracts are repaired in the same send path ([#535](https://github.com/home-lang/home/issues/535)). Passing the fixed writer by reference preserves its byte count and removes the empty-request assertion. Detaching the accumulated CONNECT envelope before starting inner TLS prevents it from being reparsed as the upstream response. The detached allocation stays alive until the TLS BIO has copied its tail, and cleanup does not touch the client after a synchronous failure could free it.

| Complete unchanged file | Published parent `fd239c3ac` | Native candidate | Pinned Bun |
| --- | --- | --- | --- |
| fetch-compress | 4 pass / 28 fail / 2 errors / 35 assertions | 32 pass / 0 fail / 78 assertions | 32 pass / 0 fail / 78 assertions |
| HTTP/2 client | 58 pass / 2 fail / 2 errors / 185 assertions | 60 pass / 0 fail / 197 assertions | 60 pass / 0 fail / 197 assertions |
| HTTP/3 client | 50 pass / 2 fail / 235 assertions | 52 pass / 0 fail / 241 assertions | 52 pass / 0 fail / 241 assertions |
| split CONNECT envelope | 0 pass / 1 fail (child panic) | 1 pass / 0 fail / 2 assertions | 1 pass / 0 fail / 2 assertions |
| proxy SSLConfig race | 0 pass / 1 fail / 1 assertion (child exit 134) | 1 pass / 0 fail / 3 assertions | 1 pass / 0 fail / 3 assertions |

The complete HTTP/2 adversarial (**15/15 / 33 assertions**) and lifetime (**7/7 / 21**, original 200-request workloads) files also pass in parent, candidate and pinned Bun. The final HTTP/3 adversarial run initially failed (**21 pass / 6 fail / 3 errors / 150 assertions**), then passed three serial full-file replays (**27/27 / 163** each). A fresh published-parent replay also failed (**19 pass / 8 fail / 4 errors / 125**), and pinned Bun had both a passing replay and a failing one (**24 pass / 3 fail / 160**). Initial-upload stalls and stream resets remain unresolved in [#539](https://github.com/home-lang/home/issues/539); passing retries do not erase these failures or establish their cause. The race test now exercises its original five-second workload and probe-count checks; no assertion was removed. An intermediate candidate fixed the writer but still leaked the split CONNECT envelope; that failed result is retained in `compress-matrix-final3.json`.

The new native fixture covers every encoding across HTTP/1, HTTP/2 and HTTP/3; shared/spilled incompressible bodies, concurrent scratch reuse, valid/invalid levels, 307/308 replay, file/empty/stream/disabled cases, cancellation after headers with GC and recovery, split CONNECT uploads and certificate rejection. Repeated sliced `Bun.file(fd)` uploads check exact bytes, caller-descriptor retention and absence of duplicated-descriptor growth; the pre-fix candidate fails the leak guard. It passes normally, with VM destruction/JSC exception checks, and in the full regression run. The parent fails; a pinned Bun control with only executable-identity and harness-import adaptations passes. Runtime units verify codec round trips for shared/spilled buffers and preservation of the unsent cursor and original body.

Native build passes **17/17 steps**, runtime units **1,827 pass / 19 skip / 0 fail** (**19/19 steps**), and sequential runtime regressions **60/60**, including all **29 native files**, full spawn (**126 passes / 5 skips / 5,484 assertions**) and full child-process (**32 passes / 1 skip / 1 TODO / 72 assertions**). The full unchanged body-stream matrix passes **9,086/9,086 / 135,984 assertions**. All five EOF/fetch files pass, including gzip **24/24 / 43** with its original **1,025 MiB** payload and streaming **110 passes / 5 TODOs**; both abort files pass. Skips and TODOs are excluded from completed parity.

Evidence: `zig-out/compress-build5-binary.json`, `compress-unit3.{json,log}`, `compress-regression2s.json`, `compress-matrix-{parent4,final5,release4}.json`, `compress-native5.json`, `compress-native-parent4.json`, `compress-native-{destruction5,control5}.json`, `compress-fd-parent4.json`, `compress-body-stream-final5.json`, `eof-fetch-compress-final5.json`, `body-abort-compress-final5.json`, `compress-h3-replay.json`, `compress-integrity5.json` and `compress-source-snapshot5.json`. **48 measured upstream test/harness/fixture sources** and **11 consulted implementations** match the pin byte-for-byte. Failed builds and intermediate attempts are retained, including unit attempt 2 (`NoSpaceLeft`, **16/19 steps**, no unit execution) and the initial adversarial failure. Only obsolete task-owned objects were removed. Ten older executables were then losslessly archived with verified decompressed hashes to reclaim space; the current executable and required replay controls stayed available. Unit attempt 3 rebuilt successfully and ran all units. Native executable SHA-256: `e16d199f8d05563ff1cb24b21c9f04c6fb50e2d7009a897b4cd62ba7fff09be7`. Verification is Darwin-only, with pinned C/C++/JSC dependencies and no Rust archive. TLS context/CA/version work remains [#532](https://github.com/home-lang/home/issues/532). Platform verification, branch integration, full source ownership and **100% logical Bun-suite compatibility under #66 remain incomplete**.

Evidence: `zig-out/h3-build{1,2,3}.{log,json}`, `h3-build3-binary.json`, `h3-final-source-snapshot.json`, `h3-lldb{2,3,4}.*`, `h3-cross-final31.json`, `h3-corpus-{candidate1,final3}.json`, `body-h3-h3-candidate2.json`, `h3-related-{parent1,candidate2,release1,h3-final3}.json`, `h3-tls-{parent1,abi1,release1,h3-final3}.json`, `h3-native-{final-parent,final3,destruction4}.json`, `h3-unit3-invalid.json`, `h3-unit4.{log,json}`, `h3-regression{3,4}s.json`, `eof-fetch-{h3-final3,h3-sequential4}.json`, `body-abort-h3-final3.json`, and `h3-source-integrity-final.json`.

### Native TLS private contexts, certificate chains and version limits

The native context layer now implements the missing behavior tracked in [#532](https://github.com/home-lang/home/issues/532), using Bun pin `4982b91e3702094330f3be3883354c52b8c01323`. User-created contexts own distinct `SSL_CTX` handles and bypass both internal caches; `addCACert` mutates only that handle. Internal contexts retain their digest-based sharing. PKCS#12 parsing preserves binary DER and view offsets, coerces the passphrase before borrowing a potentially detachable buffer, copies the returned PEM values, and frees the C allocator's buffers. Three placeholder exports are replaced by checked native host functions.

Detailed peer certificates now link the peer chain and local trust-store issuers, including self-issued roots. The JS head remains rooted across allocations; server leaf references, shared stores, store contexts and issuer references are released on success and error paths, with a 16-hop issuer cap. Legacy X509 conversion uses the JSC exception boundary. Native client authorization checks the selected hostname and retains a hostname-mismatch error. Both ordinary and Duplex-server modes are excluded from client hostname verification. TLS min/max versions survive JS parsing, config cloning, equality/hashing and native context projection; a unit test verifies both version fields affect cache identity.

Complete unchanged-file comparison:

| TLS file | Published parent | Native candidate | Pinned Bun release |
| --- | --- | --- | --- |
| node-tls-context | 3 pass / 4 fail | 7 pass / 0 fail / 28 assertions | 7 pass / 0 fail / 28 assertions |
| ssl-ctx-cache | 4 pass / 5 fail | 9 pass / 0 fail / 16 assertions | Debug-only binding unavailable; not a passing control |
| node-tls-create-secure-context-args | 5 pass | 5 pass / 13 assertions | 5 pass / 13 assertions |
| node-tls-connect-hostname-verification | 4 pass / 1 fail | 5 pass / 0 fail | 5 pass / 0 fail |
| node-tls-cert | 10 pass / 18 fail / 3 TODO | 28 pass / 0 fail / 3 TODO / 70 assertions | 28 pass / 0 fail / 3 TODO / 70 assertions |

The unchanged no-cipher-match file also passes. The new native fixture exercises private-handle and actual CA isolation, trusted/untrusted and hostname checks, detailed/abbreviated/X509 representations, real TLS 1.2/1.3 negotiation and disjoint-version rejection, client certificates, PKCS#12 Buffer/offset-view parsing, malformed inputs, repeated conversion and GC. Native normal and VM-destruction/exception-check runs pass; the published parent fails at its missing context handle. A pinned Bun control changes only executable identity and fixture location and passes. An initial test incorrectly required a client error when the server rejected missing client credentials; pinned Bun demonstrated that TLS 1.3 can close without that error. The fixture now checks no server secureConnection and no application bytes; the failed attempt is retained.

Expanded coverage includes the full peer-certificate leak test with its original workloads and memory threshold, root immutability/concurrent initialization, internal helpers, context churn, upgrade and half-open handling. Eleven Node parallel programs pass their existing BoringSSL branches; the legacy-PFX program skips its OpenSSL-only body. These branches do not establish the skipped OpenSSL protocol/multi-key matrices. Two destructor-UAF cases retain their sanitizer guards and are not counted as passes. Pinned release cannot execute the debug-only internals/churn bindings.

Final source review caught an intermediate role check that excluded ordinary servers but treated Duplex servers as clients. It now uses the full server-role predicate. A new mutual-TLS regression over a generic Duplex asserts native authorization and the exact client certificate despite a deliberately different context hostname; the earlier Home candidate fails, pinned Bun and the corrected Home artifact pass. Initial probe/control attempts with incomplete error handling or a wait for remote closure are retained; the final case awaits both handshake events and explicitly closes its transports.

The larger TLS files remain incomplete: server **31 pass / 7 fail / 122 assertions** (parent **30/8/121**, Bun **38/0/147**) exposes SNI suspension/error and ALPN callback behavior in [#542](https://github.com/home-lang/home/issues/542). Connect **26 pass / 4 fail / 1 skip / 102 assertions** (parent **20/10/1 skip/100**, Bun **28/2/1 skip/106**) retains two local session/keylog failures in [#543](https://github.com/home-lang/home/issues/543). Final Home and pinned Bun each fail the two live bun.sh OCSP-field expectations; they are preserved as failures, not counted as successful compatibility. Parent additionally failed detailed certificate and TLS-version behavior repaired here.

Native build **17/17**; runtime units **1,828 pass / 19 skip / 0 fail**, **19/19 steps**; sequential regressions **61/61**, including **30 native files**. Full spawn **126 pass / 5 skip / 5,484 assertions**; full child-process **32 pass / 1 skip / 1 TODO / 72 assertions**. Complete compression **32/32**, HTTP/2 client **60/60**, HTTP/3 client **52/52**, HTTP/2 adversarial **15/15**, HTTP/2 lifetime **7/7**, and both CONNECT files pass. The initial HTTP/3 adversarial run is **24 pass / 3 fail / 160 assertions**, followed by three complete **27/27 / 163** serial replays. Full body-stream **9,086/9,086 / 135,984 assertions**, all five EOF/fetch files and both abort files pass with original workloads and deadlines. #539 remains open: the passing replays do not erase the final artifact’s initial failure or the earlier Home and pinned Bun failures.

Evidence: `zig-out/tls532-build5-binary.json`, `tls532-unit2.{json,log}`, `tls532-candidate5.json`, `tls532-expanded5.json`, `tls532-expanded-release1.json`, `tls532-broader-parent2.json`, `tls532-native-{parent1,control6,destruction5}.json`, `tls532-regression5s.json`, `tls532-final5-results.json`, `tls532-corpus-integrity1.json`, `tls532-implementation-integrity1.json` and `tls532-source-snapshot5.json`. All **249 measured TLS test/harness/fixture sources**, **48 HTTP/regression sources** and **13 consulted TLS implementations** match the pin. Earlier build failures, the incomplete disk-exhausted parent1 attempt and the incorrect initial control assertion remain recorded; parent2 is the complete replay. Only owned reproducible objects were removed; older executable controls were losslessly archived and decompressed hashes checked. Required control executables stayed available. Final executable SHA-256: `d9649de0fa31c3b0fa935b909cf09e028a088be76bc407e29d66a8927b889e9e`.

Verification used a shared Darwin checkout; unrelated compiler changes are excluded from this checkpoint. Pinned C/C++/JSC dependencies remain, with no Rust archive. #532 retains platform/integration scope; #542/#543, HTTP/3 reliability [#539](https://github.com/home-lang/home/issues/539), skipped/TODO behavior, full source ownership and **100% logical Bun-suite compatibility under #66 remain unfinished**.

## Native TLS session and keylog delivery (#543)

Native TLS sockets now retain serialized session and NSS keylog payloads until the
Zig/JavaScript dispatch boundary can safely deliver them. The uSockets layer owns
FIFO copies on the `SSL`, releases them with the connection, and flushes session
events before keylog and application data. The socket layer copies each payload
into the exact JavaScript `Buffer` visible to listeners. Callback dispatch checks
for socket destruction between events, so a `session` listener or a same-read data
listener may close the socket without a later use-after-free. The same handlers and
ordering apply to direct TCP TLS, upgraded Duplex TLS and the named-pipe wrapper
surface.

`net.ts` retains TLS 1.2 sessions until `secureConnect`, forwards client session and
keylog callbacks through both direct and upgraded socket tables, and propagates
server keylog events. The generated socket descriptor and its checked-in Zig
fallback now include both handlers. The former strong no-op exports are removed;
the real dispatch functions reject non-TLS, null and negative-length inputs before
entering JavaScript.

The unchanged `test/js/node/tls/node-tls-connect.test.ts` advances from the
published parent's **26 pass / 4 fail / 1 skip / 102 assertions** to **28 pass / 2
fail / 1 skip / 106 assertions**, exactly matching the pinned Bun release. The two
remaining failures inspect live `bun.sh` OCSP metadata and reproduce in pinned Bun;
they are not counted as repaired. The original Duplex session/keylog case and the
session-before-destructive-data-callback case both pass with their original
five-second deadlines.

The new native lifetime regression covers Buffer shapes, newline-terminated NSS
keylog format, server TLSSocket propagation, session-before-data ordering,
destruction inside a session callback, Duplex wrapper teardown and forced GC. It
passes **20/20 independent process repetitions**. The adjacent unchanged TLS files
are **47 pass / 2 skip / 7 fail / 424 assertions**; all seven failures remain the
SNI/ALPN callback work tracked in [#542](https://github.com/home-lang/home/issues/542).

Final verification: native build **17/17 steps**, runtime units **1,828 pass / 19
skips / 0 failures** with **19/19 build steps**, and **62/62 sequential runtime
regression commands**. Scoped Pickier, Zig formatting and whitespace checks pass.
The candidate executable SHA-256 is
`ad1800ecef37c99a21f912ed45e56653f994cfaddc340f2435f6b90b9451b757`.

The debug build currently links the pinned Bun release object
`build/release/obj/packages/bun-usockets/src/crypto/openssl.c.o`; that object already
contains the pending-event ABI used here. Home's checked-in `openssl.c` now carries
the corresponding logical source implementation and compiles cleanly with the
release object's exact compile-command flags and Home's headers, but this checkpoint
does not claim that Home rebuilt or owns the linked native dependency. Verification
used the shared Darwin checkout; Windows/Linux execution, branch integration,
[#542](https://github.com/home-lang/home/issues/542), skipped/TODO behavior, full
native source ownership and **100% logical Bun-suite compatibility under
[#66](https://github.com/home-lang/home/issues/66) remain unfinished**.

Evidence: `zig-out/tls543-unit-final.log`, `tls543-regressions.json`,
`tls543-repeat.json`, focused complete-file and adjacent TLS run records, and the
successful transformed release compile command for Home's `openssl.c`. The initial
unrelated `Bun.ArrayBufferSink` unit trap passed on direct replay and the complete
cached rerun; it is not counted as a successful run.

## Native TLS SNI suspension and ALPN selection (#542)

TLS listeners now carry protected `serverName` and `alpnCallback` handlers from
the JavaScript socket configuration into Home's Zig listener and accepted-socket
dispatch. A ClientHello invokes `SNICallback` for every connection, including a
name equal to the listener hostname. Synchronous callbacks may select a wrapped
or raw native `SecureContext`, return no context for static/default fallback, or
abort with the original error. Asynchronous callbacks park BoringSSL's
select-certificate state and resume it through a real generated `resumeSNI`
socket method; late and duplicate resolutions release their owned context and
become harmless no-ops.

The native selector saves and restores the loop's shared BIO routing state
around JavaScript. Socket destruction inside SNI or ALPN dispatch therefore
defers SSL teardown until the BoringSSL frame unwinds. Home's checked-in
uSockets source now contains the matching pending-certificate state, early
ClientHello server-name parser, static-tree fallback, context ownership rules,
deferred detach protocol and public resume ABI. It compiles with the pinned
release object's exact C compile flags and Home headers. The debug binary still
links the pinned Bun object; this is logical source parity, not a claim that the
dependency was rebuilt by Home.

Dynamic `ALPNCallback` receives the offered protocol list and SNI name, accepts
only a protocol the client offered, and reports throws or invalid selections as
`tlsClientError`. Because ALPN selection is an `SSL_CTX` property, Home also
reinstalls its selector whenever SNI hands the connection to a synchronous,
asynchronous, or `addContext` context. This closes a composition boundary not
covered by Bun's server file: SNI and ALPN now work together when the SNI
callback rotates certificates.

The complete unchanged `node-tls-server.test.ts` advances from **31 pass / 7
fail / 122 assertions** to **38 pass / 0 fail / 147 assertions**, exactly
matching pinned Bun. The seven-file TLS sweep is **120 pass / 1 skip / 3 TODO /
2 fail / 380 assertions**. Both failures inspect live `bun.sh` OCSP metadata and
reproduce in pinned Bun; they remain failures. The new native regression covers
sync and async selection, wrapped and raw contexts, same-host precedence,
non-Error rejection, ALPN selection/error propagation, combined SNI+ALPN,
callback destruction, late resolution, repeated connections and forced GC. It
passes **20/20 independent processes** and VM destruction/JSC exception checks.

Final verification: native build **17/17 steps**, scoped runtime units **1,828
pass / 19 skips / 0 failures** with **19/19 build steps**, and **63/63 sequential
runtime regression commands**, including every native regression, full spawn
and full child-process. Scoped Pickier still reports existing unused-variable
findings outside these callback changes in the vendored `net.ts`/`tls.ts`; no
passing lint claim is made. Whitespace checks and Zig formatting for authored
Zig sources pass. Candidate executable SHA-256:
`febb4ccec5d7b99ae893c2501f88ace9585f4e45a2743b28a9055049060e5a3d`.

Evidence: `zig-out/tls542-corpus-final.json`, `tls542-unit-final.log`,
`tls542-regressions.json`, `tls542-repeat.json`, the native destruction run,
and `tls542-c-source-compile.json` from the successful transformed release
compile command for Home's `openssl.c`. Verification is Darwin-only and still
uses pinned C/C++/JSC
dependencies without a Rust archive. Windows/Linux execution, branch
integration, skipped/TODO behavior, full source ownership and **100% logical
Bun-suite compatibility under [#66](https://github.com/home-lang/home/issues/66)
remain incomplete**.

## HTTP/3 verification isolation (#539)

The intermittent initial-upload failures tracked in #539 reproduce as a host
contention artifact, including in the pinned Bun release, rather than a Home
transport divergence. In a serialized alternating control, the complete
unchanged `fetch-http3-adversarial.test.ts` passed **12/12 Home processes** and
**12/12 pinned Bun processes**; every process reported **27 tests / 163
assertions** under the original five-second case deadlines.

Three deliberately concurrent waves launched eight copies of that same file at
once. Home passed **11/12** processes and pinned Bun passed **5/12**. Every
ordinary failure had the historical shape: the first 64 KiB cases expired at
five seconds, a pull-stream request reset immediately, then later sizes
recovered. One pinned Bun process extended the same sequence into the first 512
KiB request. An eight-process socket snapshot showed sixteen distinct UDP
ports, excluding accidental port sharing. The host simultaneously had an
unrelated release Zig compile consuming one CPU and about 4.4 GiB, plus other
active system work, on eleven logical CPUs.

This is the environment correction required by #539: heavyweight HTTP/3 corpus
files are verified serially and are not launched alongside other native corpus
processes or builds. The upstream deadlines, workloads, protocol selection and
assertions remain unchanged; no transport retry, sleep, skip or fallback was
added. A separate UDP-proxy diagnostic that dropped the first client datagram
confirmed normal retransmission in all four Home/Bun client-server directions.
Thirty further Home/Home first-datagram-loss processes passed; an earlier cold
diagnostic took 10.2 seconds and is retained rather than counted as a passing
five-second corpus result.

Evidence: `zig-out/h3-539-repro.json`, `h3-539-concurrent.json`,
`h3-539-sockets.json`, `h3-539-sockets.lsof`, `h3-539-loss.json`, and the
per-process stdout/stderr artifacts. The checked-in `quic.c`, `quic.h`,
`H3Client.zig`, and all seven `h3_client` modules match the pinned source. This
resolves the specific
intermittent original-file observation; Darwin-only platform/integration,
native dependency ownership and complete logical Bun-suite parity remain open
under #530 and #66.

## Poll-parked Blob I/O ownership (#569)

`Bun.file(path).text()` and byte-backed `Bun.write(path, data)` now use Bun's
dedicated process-wide I/O watcher in Home instead of pairing its intrusive
`Poll`/`Request` types with the generic per-thread loop. Home's async namespace
also exposes the real platform waker and zero-time read/write readiness probes;
the former placeholder read probe returned `ready` for every descriptor and
made a nonblocking FIFO spin permanently on `EAGAIN`.

Each pollable Blob task registers with its creating VM before its first work-pool
dispatch. Individual worker hops join the existing native shutdown barrier,
while the longer-lived registry owns the task while it is parked. The
worker-to-poller handoff has an atomic parking/readiness handshake, so an event
that arrives during registration cannot schedule the same intrusive task before
the current callback releases it. Shutdown closes new pollable admission, joins
active worker hops, detaches every remaining poll registration, closes owned
descriptors, releases Blob stores and promise roots, and never re-enters the
stopped JavaScript loop.

The dedicated watcher now has an atomic queued/running/rerun request state.
Darwin close callbacks run only after `EV_DELETE` and any queued event are
consumed; close batches use a zero timeout so teardown never waits for unrelated
readiness. An `EAGAIN` result marks either read or write fd as pollable instead
of retrying the same immutable syscall result forever.

The deterministic regression uses real FIFOs whose peer holds both ends open
without transferring data. It proves that blocked reads and buffer-filling
writes leave the shared work pool, then verifies bounded Worker termination and
exactly one native cancellation per operation. It passes six consecutive Debug
processes and ReleaseFast. The complete installation-shaped runtime aggregate
passes **68/68** in both modes, native `home_rt` passes **1,827 / 19 skipped / 0
failed**, and the unchanged upstream `bun-file-read.test.ts`, `blob-write.test.ts`,
and `worker_blob.test.ts` files pass **16/16**. No assertion, workload, deadline,
or skip was weakened. The separate optimized regular-file Blob-to-Blob copy gap
found during this audit is tracked honestly in
[#676](https://github.com/home-lang/home/issues/676); full parity remains open
under [#66](https://github.com/home-lang/home/issues/66).

## Optimized `Bun.write` file copies (#676)

Regular-file Blob-to-Blob writes now preserve Bun's optimized whole-file copy
path without confusing a lazily cached `BunFile.size` with an explicit slice.
Blob range identity is carried separately from the numeric offset and length,
including through structured clone version 4; older version 1-3 payloads remain
readable. Size resolution clamps a bounded slice to the backing file instead of
expanding it to EOF.

The POSIX copy worker applies source offsets and lengths, destination offsets and
length caps, exact returned byte counts, prefix preservation, final truncation,
mode application, `createPath`, and filesystem errors. Whole unsliced files keep
the native clone/copy-file fast paths. Bounded Darwin and FreeBSD copies use the
shared read/write primitive, while Linux keeps `copy_file_range`/`sendfile`/
`splice`; unknown-length Linux copies continue until EOF. The shared bounded
primitive no longer falls through into its unbounded loop after consuming the
requested range. Windows passes the same explicit range metadata and uses
positioned libuv I/O only for ranged copies, retaining `uv_fs_copyfile` for
whole files.

The focused regression covers observed empty and nonempty destinations, source
slices, destination slices, combined ranges, exact counts, and a
structured-cloned source slice. The unchanged upstream `bun-write.test.js`
passes **33/33**, and the unchanged Blob-name plus structured-clone files pass
**37/37**, in Debug and ReleaseFast. The installation-shaped runtime aggregate
passes **69/69** in Debug and ReleaseFast; native `home_rt` passes **1,827 / 19
skipped / 0 failed**. No assertion, workload, deadline, or skip was weakened.
This closes [#676](https://github.com/home-lang/home/issues/676); full suite
parity remains open under [#66](https://github.com/home-lang/home/issues/66).

## WebView host startup and native corpus restoration (#693)

Home now handles `BUN_INTERNAL_WEBVIEW_HOST` before normal CLI dispatch,
standalone payload detection, or JavaScriptCore initialization. On macOS the
private child entry validates the inherited descriptor as a nonnegative `u31`
and enters `Bun__WebView__hostMain`, letting WebKit own the process main thread
and CoreFoundation event loop. The parent continues to launch Home's own
executable and communicate over its native socket pair.

The shell integration matrix and both complete WebView matrices now route to
the native test runner. Their whole-file `test.todo` replacements and the
`rewriteNativeTodoCorpus` helper are removed. Chrome WebSocket transport keeps
its existing native route. The original source files, assertions, workloads,
and deadlines are preserved; upstream TODOs remain visible and do not count
as implemented behavior.

This is startup and corpus-routing integration. WebView's C++ backend is still
linked from the configured external Bun artifacts described above. Its source
mirror does not establish independent Home build ownership or cross-platform
verification. Other corpus adapters, upstream TODOs/skips, and the full suite
remain under [#202](https://github.com/home-lang/home/issues/202) and
[#66](https://github.com/home-lang/home/issues/66).

A tracked-path audit against Bun `4982b91e3702094330f3be3883354c52b8c01323`
finds all **12,996 paths present**: 12,990 byte-identical regular files, five
identical symlinks (including one intentionally dangling fixture symlink), and
one different `expectations.txt`.
The expectation difference removes four upstream FAIL entries (bunx and three
HTTP/2 files); executable test sources are unchanged. This is a source-integrity
audit, not a passing-suite claim.

Both optimized native builds pass **46/46 steps**. With the final binary,
the complete unchanged WebKit file passes **57 / 1 upstream TODO / 0 failures /
141 assertions**, and shell passes **378 / 83 upstream TODOs / 0 failures /
1,035 assertions**. The first strict Chrome run reports **51 pass / 1 failure /
117 assertions**: its first navigation exceeds the original five-second
deadline. Pinned Bun passes **52/52 / 117 assertions**. Five alternating
fresh-process two-test startup probes pass in both binaries; a later full
ordinary Home corpus route passes **52/52**. These passing probes and the later
run do not erase the initial failure, now tracked in
[#694](https://github.com/home-lang/home/issues/694).

The four ordinary corpus routes execute **487 passes / 89 upstream TODOs /
0 failures / 0 unsupported registrations**. The Chrome WebSocket file supplies
**zero passes and five TODOs**; it contributes no implemented behavior. No
production retry, warm-up, sleep, deadline extension, or assertion rewrite was
added. Whole-suite parity and Chrome startup reliability remain incomplete.

Zig formatting, documentation Pickier, and whitespace checks pass. Full
repository Pickier reports the previously recorded **59,302 findings (31,238
errors and 28,064 warnings)**; no passing repository-wide lint claim is made.
The README's `~/Code/Apps/settlers-iii` checkout is absent on this host, so its
integration gate is unavailable.

The optimized aggregate (`zig build test --summary all -j2
-Doptimize=ReleaseFast`) does **not** pass. Its completed native runtime unit
artifact reports **1,826 passes / 19 skips / 0 failures**. TypeScript
conformance reports **1,418 passes / 1 failure** in `objectRestAssignment`
([#695](https://github.com/home-lang/home/issues/695)). Both Bake integration
scripts fail with ReleaseFast shared runtime modules; the scripts assume
experimental Bake is enabled, and a separate explicit opt-in reproduction
confirms Home's shared feature flags still ignore that switch
([#696](https://github.com/home-lang/home/issues/696)). This is not a claim about
the default Debug aggregate's Bake result.

The corpus unit artifact reaches **13.7 GB sampled footprint / 14.4 GB peak**
in its existing bootstrap Request-allocation stress test. That process was
terminated, and the aggregate was stopped when its runner launched another
corpus process. The aggregate exits 143 and remains incomplete; original
workloads and thresholds are unchanged
([#697](https://github.com/home-lang/home/issues/697)). The new shell/WebView
source-restoration regression was then executed alone through the compiled
artifact's standard Zig test-server protocol: **1 pass, zero logged errors,
zero leaks**. The artifact contains 1,465 tests; no pass credit is assigned to
unrequested tests.

Verified optimized Home executable SHA-256:
`33e631b52e174a4afe87b306d387ee1669c4930e94eb533a9b5862cc2305feba`.

## Shared feature switches and array-rest flow types (#695, #696)

The shared runtime now reads `BUN_FEATURE_FLAG_EXPERIMENTAL_BAKE` and
`BUN_FEATURE_FLAG_NO_LIBDEFLATE` through the existing typed environment-variable
API. Bake follows the native canary/debug/explicit-opt-in predicate, while its
debugging features remain tied to canary/debug builds. Supported targets use
libdeflate unless the opt-out is enabled. This removes the old static fallbacks
that were left behind after the environment API was ported.

The Home Bake integration scripts now explicitly opt into the experimental
feature, matching the upstream corpus harness. Production output, missing-config
failure, development serving, HMR recovery, browser-input validation and framework
routing assertions are unchanged. Both complete integration scripts pass against
the optimized native executable. The previous executable still fails the
production script with explicit opt-in; setting the flag alone does not satisfy
the regression. The final executable rejects `build --app` with the flag absent,
`0`, or `false`, creates no output, and succeeds with the explicit opt-in.

The complete unchanged pinned `js/web/fetch/fetch-gzip.test.ts` passes
**24/24 / 43 assertions** in a fresh strict-native process with
`BUN_FEATURE_FLAG_NO_LIBDEFLATE=0`, and **24/24 / 43 assertions** with the flag
set to `1`. The original gzip, redirect, chunking, coding and empty-body
assertions and deadlines are preserved.

Array binding flow tracking now uses the existing rest-source type calculation
before recursively recording a rest target. A rest binding retains the remaining
array or tuple slice instead of being overwritten with the type of one element.
The existing nested object/array-rest regression now requires zero diagnostics,
so a different error code cannot conceal the failure. New negative cases reject
incorrect array element types and reversed tuple tails. The focused checker
artifact passes **4/4**; the complete TypeScript conformance artifact passes
**1,419/1,419**, including the original `objectRestAssignment` fixture. The
standalone `home-tsc --noEmit --target es2015` reproduction also exits zero
without diagnostics.

The focused native feature-flag unit artifact passes **6/6** with defaults,
and **6/6** in each fresh process with both switches explicitly set to `0`
and to `1`. Its build passes **23/23 steps**. Zig formatting, script syntax,
documentation Pickier and whitespace checks pass.

The optimized native build passes **46/46 steps**. This closes the diagnosed
feature-switch and nested-rest failures in
[#696](https://github.com/home-lang/home/issues/696) and
[#695](https://github.com/home-lang/home/issues/695), respectively. It does not
establish a completed full aggregate: the interrupted Request stress case
[#697](https://github.com/home-lang/home/issues/697), intermittent Chrome startup
[#694](https://github.com/home-lang/home/issues/694), other corpus adapters and
external native build ownership remain under
[#66](https://github.com/home-lang/home/issues/66).

Verified optimized Home executable SHA-256:
`65a1dadf074f6d9a4fa613b6795f7bbd44c8254d328d4960bc38909e7f7c87d7`.

## Native Request corpus and isolated engine dispatch (#697)

All four tracked files under `js/web/request` now route to Home's production
native test runner. This covers Request construction/body cloning, subclass
getter and invalid-header dispatch, clone/allocation stress, and method-string
allocation. The prior bootstrap-only stress/subclass unit coverage is replaced
by complete native file execution with exact pass counts and retained-source
checks for every workload, memory threshold, type import and subclass behavior.
No source file, loop count, assertion, timeout, skip or memory counter changes.

The public file, directory, subset and full-gate entry points now initialize the
bootstrap VM only for files that still require that adapter. Native corpus files
launch Home directly without constructing the unused bootstrap context or
loading its prelude. A mixed-dispatch regression retains coverage for both
native Request execution and the remaining bootstrap microtask path.

Before routing changes, strict-native Home and pinned Bun each pass all four
unchanged files: **12 clone/allocation tests, six method-allocation tests, two
subclass tests, and four construction/body tests**. With the final Home binary,
the ordinary Request directory command reports **four files / 24 passes / zero
failures / zero TODOs / zero unsupported cases**. The ordinary shell integration
route remains **378 passes / 83 upstream TODOs / zero failures**.

Direct native profiling with `/usr/bin/time -l` preserves the complete stress
workloads and records peak physical footprints of **22,594,376 bytes** for clone
stress and **194,872,232 bytes** for method-allocation stress. Those files pass
**12/12 / 12 assertions** and **6/6 / six assertions**, respectively. The ordinary
clone route reports RSS deltas of **0–13 MB**, below its unchanged 30 MB threshold.
These are measurements of the real native execution path. They do not claim a
repair to the obsolete bootstrap Request implementation, whose earlier stress
execution reached a 14.4 GB peak and was interrupted.

The harness has a dedicated `test-home-harness` build step and optional
`-Dhome-test-test-filter=<substring>` selector. The default selector is empty;
full harness registration is retained. Its test entry point explicitly retains
the real native VM, generated-class and N-API registration exports required by
the linked C++ objects. It discovers nested test modules independently of the
facade smoke tests and rejects a run containing only its registration hook.

The focused command `zig build test-home-harness
-Dhome-test-test-filter="native Request" -Doptimize=ReleaseFast -Denable_jsc=true
-j2 --summary all` passes **23/23 build steps and 4/4 tests**. Independent
metadata inspection confirms the four are the registration guard and the three
named Request routing, full-matrix execution and mixed-engine dispatch
regressions. The actual run takes seven seconds; an earlier registration-only
run received no coverage credit. The complete original Request workloads are
executed by the matrix regression. Formatting, documentation Pickier and
whitespace checks pass, and the pinned tracked-source audit retains 12,990
identical regular files, five identical symlinks, one differing expectations
file and zero missing paths.

The adjacent Headers/Response activation and fixture-process context are tracked
in [#698](https://github.com/home-lang/home/issues/698).

The optimized build passes **46/46 steps**. Complete aggregate and Bun parity
remain unverified; other adapters, native dependency/build ownership and
[#694](https://github.com/home-lang/home/issues/694) remain under
[#202](https://github.com/home-lang/home/issues/202) and
[#66](https://github.com/home-lang/home/issues/66).

Verified optimized Home executable SHA-256:
`acc4837aed857184e7b3d1107e48126c1c0d819e8ae85ff2a61ddb6215ea567f`.

## Native Headers/Response corpus and fixture launch context (#698)

All six original Headers/Response files in `js/web/fetch` now execute through
Home's native test runner. Their ordinary corpus routes cover Headers
construction, case retention, WebIDL validation, serialization, Response
construction/cloning and cyclic stream collection. The original Response inline
snapshot and both 10,000-iteration cyclic workloads, including the 100-stream
heap limit, remain unchanged.

Native corpus children now start from the mirrored Bun project directory (the
parent of the corpus's `test` directory). This gives fixture-relative paths and
`process.cwd()` the same relationship as upstream. The original Response
snapshot previously failed in both runtimes when launched from Home's outer
repository directory; the correct project cwd fixes that mismatch without
rewriting the snapshot or its output. Home's VM launcher also preserves that
root when it recognizes absolute corpus paths; its earlier rewrite moved one
directory too high. The tracked relative `packages/runtime/test/src -> ../src`
link exposes Home's actual runtime source at the expected project-relative
location, so source-reading shell fixtures retain their real inputs.

An explicit capture option supplies this corpus context. Before the child VM
starts, it enables `BUN_FEATURE_FLAG_INTERNAL_FOR_TESTING` and supplies
`BUN_GARBAGE_COLLECTOR_LEVEL=0` only when that variable is absent or empty,
matching the original harness's startup prerequisites. Nonempty GC overrides
are retained. A preload runs too late to enable the release VM's internal
module-loader gate. Generic captured invocations retain their inherited context;
relative executable overrides are resolved against the caller's cwd before the
corpus child changes directories.

The next body/stream activation is tracked in
[#699](https://github.com/home-lang/home/issues/699). Its seven original files
have separate strict-native Home/Bun baselines of **9,467 passes / four upstream
skips / zero failures per runtime**, including all 9,086 body-stream cases and
the HTTP/3 matrix. Ordinary native activation and removal of body-clone-specific
bootstrap substitutes remain pending there. These baselines used the previously
published `5e45c58a3` Home binary; upstream skips receive no implementation credit.

Final optimized verification: **46/46 build steps** and **23/23 focused harness
steps / 6/6 tests**. Independent test metadata identifies the registration guard
and all five named matrix, source-preservation, environment, child-launch and
relative-executable regressions. The existing CLI argument helper test also
passes in isolation for root, directory and file arguments. The first focused
run's **4/5 result** exposed the additional absolute-path CLI cwd defect and is
not counted as passing evidence.

Ordinary individual routes and the combined six-file Home command both report
**170 passes / zero failures / zero TODOs / zero unsupported cases**. Pinned Bun
controls execute the same six files with **170 passes / 750 assertions / one
original inline snapshot**. The final Home absolute-path/preload Response
reproduction passes **14/14 / 41 assertions / one snapshot**. Relative executable
overrides are exercised by the ordinary route checks.

Adjacent ordinary routes pass: Request **24/24**, shell **378 passes / 83 upstream
TODOs**, WebKit **57 passes / one upstream TODO**, bootstrap microtasks **2/2**,
and the Node readable script. The intentional indexed-property failure fixture
is correctly recognized as an expected failure. All these routes report zero
unexpected failures and zero unsupported cases. Corpus source bytes remain
identical to the pin except for the existing expectations-file difference;
formatting, documentation Pickier and whitespace checks pass.

This completes [#698](https://github.com/home-lang/home/issues/698). Full
aggregate execution, the remaining adapters and independent native build
ownership are still incomplete under [#66](https://github.com/home-lang/home/issues/66)
and [#202](https://github.com/home-lang/home/issues/202); the previously observed
Chrome startup failure remains in [#694](https://github.com/home-lang/home/issues/694).

Verified optimized Home executable SHA-256:
`f7e0abf6e3e75795c70f48221810814e986bcfa52c80cda7a6f614d82a29257f`.

## Native body/stream corpus and clone substitute removal (#699)

Seven original files in `js/web/fetch` now use Home's native test runner:
`body-async-iterator`, `body-clone`, `body-mixin-errors`, `body-stream-excess`,
`body-stream`, `body`, and `request-cyclic-reference`. The complete matrix
includes all HTTP/3 transport cases, Request/Response conversion paths, direct
and default streams, delayed and immediate consumers, child-process ownership
checks and cyclic stream collection.

The obsolete bootstrap clone path no longer fabricates subprocess output,
deduplicates chunks based on the fixture filename, or selects special pull-stream
handling for that filename. Both removed helper definitions and all call sites
are gone. General chunk readers now retain their input chunks without the
fixture-specific deduplication. The former bootstrap clone test executes all
seven original files through the public native route; additional regressions
retain every stream matrix dimension and check that the substitutes stay absent.

Original workloads remain intact: eight sibling clones and 64 allocation-churn
bodies in the ownership child; two-million-character body strings with the
original 50-iteration initial phase, two 40-iteration measurement blocks and
50 MB limit; and both 10,000-iteration Request cyclic-reference loops with their
100-stream heap limit. All child code, GC calls, assertions and upstream skips
are unchanged. No extra warm-up, retry, timeout increase or workload reduction
is introduced.

The next Blob activation/removal batch is
[#700](https://github.com/home-lang/home/issues/700). Its six original files have
separate strict-native Home and pinned Bun baselines of **65 passes / zero
failures, skips or TODOs / 215 assertions / four snapshots per runtime**. These
baselines used the previously published `649c3c48f` Home binary. Native ordinary
routing and removal of the Blob UTF-16 child interception and simulated
array-prototype descriptor remain pending there.

Final optimized verification passes **46/46 build steps** and **23/23 focused
harness steps / 4/4 tests**. Independent test metadata identifies the three named
full-matrix, ownership/removal and stream-dimension regressions plus their
registration guard. The ordinary grouped Home command executes all seven files
and reports **9,467 passes / four upstream skips / zero failures / zero
unsupported cases**. The existing summary records those four skips in its TODO
counter. Files execute in isolated native child processes; this is not a
single-VM full-suite aggregate.

Adjacent grouped Headers/Response remains **170/170**. Bootstrap FormData
boundary/crash coverage passes **5/5**, and microtasks pass **2/2**. The adjacent
Request directory exposed an original deadline failure: its last clone-stress
case took **5,899.42 ms** against the unchanged **5,000 ms** limit. That file
reported **11 passes / one failure / 12 assertions**, with RSS deltas of 0–9 MB.
The directory summary reports one failed file and 12 passes from the other
three files.

One subsequent diagnostic comparison per runtime passes the unchanged clone
file in pinned Bun, previous Home and current Home. Their final clone cases take
**1,406.89 ms**, **1,492.39 ms** and **889.05 ms**, respectively. These variable
measurements do not erase the failed ordinary run or establish its cause. The
original deadline failure remains open in
[#701](https://github.com/home-lang/home/issues/701); no retry policy, extra
warm-up, timeout change or reduced workload was introduced.

The final corpus audit retains 12,990 identical regular files, five identical
symlinks, one historical expectations-file difference and zero missing paths.
Zig formatting, documentation Pickier and whitespace checks pass. This completes
[#699](https://github.com/home-lang/home/issues/699)'s native body activation and
clone-substitute removal. Remaining adapters, native build ownership, full
aggregate/parity and the observed Request/Chrome deadline failures remain under
[#66](https://github.com/home-lang/home/issues/66),
[#202](https://github.com/home-lang/home/issues/202), #701 and
[#694](https://github.com/home-lang/home/issues/694).

Verified optimized Home executable SHA-256:
`68fcba6aed61397b1fe94fe1c2e4291644e68324c6ee4097f2a9f5adfabc181f`.

## Native Blob corpus and prototype/child substitute removal (#700)

All six original `js/web/fetch/blob*.test.ts` files now execute in Home's native
test runner. They cover array fast paths and mutation, copy-on-write behavior,
File and Bun.file name ownership, allocation failures, file writes/stat/snapshots,
Blob module imports, UTF-16 decoding and sliced-body streaming.

The bootstrap adapter no longer intercepts the UTF-16 child process and computes
a substitute result. It also no longer overrides `Object.defineProperty` to
store an `Array.prototype[1]` descriptor separately or looks up that simulated
descriptor while collecting Blob parts. Both definitions, their call sites and
the synthetic descriptor lookup are removed. The original native array test
installs and deletes the actual prototype getter and asserts its invocation.

The focused matrix executes every original file, including both 2,000-iteration
File/Bun.file ownership loops, real child processes, post-GC reads, original
allocation-limit APIs and buffer sizes, and the unchanged snapshots. The former
bootstrap getter substitute test is replaced with removal/workload checks; the
bootstrap byte-storage and copy-on-read regression remains selected to verify
the shared code after removing the global property override.

The next HTML web activation/removal batch is
[#702](https://github.com/home-lang/home/issues/702). Its five original files have
separate native Home/Bun baselines of **145 passes / one upstream platform skip /
zero failures / 530 assertions per runtime**, using the previously published
`04644b2d0` Home binary. That batch includes removal of fabricated FormData JSON
child output and a fabricated RSS-result branch. The original native file-error
child measures **100 iterations / 1.77 MB growth**, within its original 10 MB
non-ASAN threshold. The Linux-only multipart memory case is skipped upstream on
this macOS host and receives no implementation credit.

Final optimized verification passes **46/46 build steps** and **23/23 focused
harness steps / 4/4 tests**. Independent metadata identifies the six-file matrix,
retained bootstrap storage regression, removal/workload checks and registration
guard. The ordinary grouped Blob command reports **65 passes / zero failures /
zero TODOs / zero unsupported cases**, preserving all four original snapshots.
The previously established pinned Bun controls cover the same 65 tests with
215 assertions and four snapshots.

Adjacent ordinary routes pass in this run: body/stream **9,467 passes / four
upstream skips**, Headers/Response **170/170**, Request **24/24**, bootstrap
FormData **5/5** and microtasks **2/2**. All report zero unexpected failures and
zero unsupported cases. The earlier Request deadline failure remains open in
[#701](https://github.com/home-lang/home/issues/701); this successful run does
not establish its cause or repair it.

The source audit now checks mirrored contents directly against Git blob objects
at pin `4982b91e3702094330f3be3883354c52b8c01323`, including raw symlink targets
and executable modes. It verifies **12,990 identical regular files, five
identical symlinks, zero missing paths and zero executable-mode differences**;
the sole content difference is the historical `expectations.txt` metadata.
Zig formatting, documentation Pickier and whitespace checks pass.

This completes [#700](https://github.com/home-lang/home/issues/700)'s native Blob
activation and substitute removal. [#202](https://github.com/home-lang/home/issues/202)
now explicitly labels its old adapter-based green result as historical evidence,
not proof of logical parity. Full native aggregate execution, remaining semantic
substitutes and native build ownership are still incomplete under
[#66](https://github.com/home-lang/home/issues/66), as are the Request and Chrome
deadline investigations in #701 and [#694](https://github.com/home-lang/home/issues/694).

Verified optimized Home executable SHA-256:
`e444d3378dc349b89bf786228995209ae9f6e88d40ceb8ce80d34c12d7c90c65`.

## Native HTML web corpus and faithful discovery audit (#702, #703)

All five original files in `js/web/html` now route through Home's native test
runner: FormData file-read failure ownership, multipart serialization, FormData,
URLSearchParams and HTMLRewriter doctype removal. The bootstrap adapter no longer
fabricates the FormData-to-JSON child's output or returns invented RSS values
for the file-read failure child. Both dispatch paths and the JSON substitute
helper are removed.

The native matrix executes the original files with their real children and
assertions. The file-read failure case retains its 256 KiB input, ten warm-up
iterations, 100 measured iterations, two real RSS measurements and original
10 MB non-ASAN growth limit. FormData retains its 100,000-iteration workload and
numeric-key JSON child. The Linux-only multipart memory case retains its
upstream platform guard; a macOS skip receives no implementation credit.

The broader audit in [#703](https://github.com/home-lang/home/issues/703) confirms
that the current 4,708-file classifier is not a faithful complete upstream test
inventory. Exact production Home predicates report **175 native test-runner
routes, 266 native script routes and 4,267 bootstrap routes**, including this
HTML activation. These are routing counts, not passing-test counts.

Exact discovery functions from the pinned Bun CI runner find **4,754 tracked
paths and zero untracked paths** in the mirror under local Darwin arm64 context,
before expectations, include/exclude filters, sharding, integration setup and
vendor selection. Home omits **78** of those paths and includes **32** others,
including helper and negative fixtures. Four native mode differences and a
missing upstream Node test config also require reconciliation. The full path
sets, source hashes, context and limits are retained in
[the initial discovery audit](./bun-corpus-discovery-audit-before-native.json).
Reproduce it with `python3 scripts/audit-bun-corpus-discovery.py --zig /path/to/zig
--output audit.json`; the script reads the corpus pin and extracts the actual
Home and upstream predicates without importing the upstream CI runner module.

Mode differences need semantic review: upstream's textual `node:test` check can
match a builtin-name assertion or a commented-out test. Neither zero-body
fixtures nor upstream skips establish implemented coverage. A single native
recursive test command also uses different discovery rules from the CI runner.
The next migration must cover the intended inventory, original runner modes and
startup context, real child execution and truthful failures while removing the
remaining adapter fallback. The historical adapter-based green result remains
insufficient evidence of logical parity under
[#66](https://github.com/home-lang/home/issues/66) and
[#202](https://github.com/home-lang/home/issues/202).

The native triage scanner no longer retries per-test timeout failures with
`--timeout 60000` or reclassifies them as `slow`. Original deadlines remain part
of acceptance, including for debug builds. A deliberately failing deadline
fixture executed once under pinned Bun and remained classified as failed;
this is a scanner negative control, not Home corpus coverage. Shell syntax and
whitespace checks pass. Resource-bound confirmations, discovery completeness,
mode/context reconciliation and full result preservation remain part of #703;
the triage scanner is not the final acceptance gate.

Final optimized verification of the integrated runtime tree at `e1a5d0e20`
passes **46/46 build steps** and **23/23 focused harness steps / 3/3 tests**.
Independent binary metadata confirms the original-file matrix, the
substitute-removal/workload checks and the registration guard. Ordinary HTML
directory execution reports **145 passes / one upstream skip / zero failures /
zero unsupported cases**. A separate single-native-VM HTML directory run also
passes **145 tests / one upstream skip / zero failures / 530 assertions**,
matching the fresh pinned-Bun directory control. This is an HTML aggregate,
not a full-corpus aggregate.

The real Home file-error child reports **100 iterations / 1.78 MB growth**, and
the pinned-Bun child reports **1.75 MB**; both satisfy the original 10 MB limit.
An initial control invocation used incorrect startup variable names and could
not load `bun:internal-for-testing`; that setup failure is retained separately.
The corrected control uses the same internal-binding and GC startup variables
as Home's native corpus launcher. No original assertions or deadlines changed.

Adjacent ordinary routes pass: Blob **65/65**, body/stream **9,467 passes / four
upstream skips**, Headers/Response **170/170**, Request **24/24**, bootstrap
FormData **5/5** and microtasks **2/2**. The earlier Request deadline failure in
[#701](https://github.com/home-lang/home/issues/701) remains unexplained; this
passing run does not close it. The Chrome deadline investigation remains open
in [#694](https://github.com/home-lang/home/issues/694).

The final pinned-object audit verifies **12,990 identical regular files, five
identical raw symlinks, zero missing paths and zero executable-mode differences**;
only the historical expectations metadata differs. Zig formatting, scoped
Pickier and whitespace checks pass. Durable verification logs are under
`zig-out/bun-port-702/`. This completes #702's HTML activation and removal of its
two FormData substitutes. The remaining adapter paths, faithful full-suite
execution, platform verification and native build ownership remain incomplete
under #66, #202 and #703.

Verified optimized Home executable SHA-256:
`4a937ded48d609b76e336fdc192dd96439653a228073a234aaafcba176a5e783`.

## Native-only corpus discovery and execution (#703)

The corpus runner now executes every discovered original file in Home's native
runtime. Its synthetic JavaScript prelude, source rewrites, fixture-specific
outputs and adapter-only tests have been removed. The original pinned Bun test
files remain intact; existing native execution matrices and workload/accounting
checks are retained. The old N-API concurrency override is also removed.

Discovery now matches the pinned CI runner's full relative paths, extensions,
Node/cluster families and hidden/dependency exclusions. It includes all 78
previously omitted entries and excludes the 32 helpers previously treated as
independent tests. The reproduced pre-exclusion inventory has **4,754 entries**,
all native: **1,863 test-runner entries and 2,891 script entries**, with zero
missing/extra paths or runner-mode differences. These are route counts, not
passing-test counts. The audit separately identifies 23 comment-only sources
that cannot establish implemented-feature coverage.

The exact upstream Node project configuration is restored outside the pinned
test tree. Native launches pass its original preloads and disabled-auto-install
policy, and the CLI preserves an explicit config instead of injecting a second
default. Top-level Node assertions still use the upstream process-exit contract;
failed assertions or real failed children must remain failures. Comment-only
files contribute no passing checks. Native ESM smoke coverage now executes the
original static import instead of testing a bootstrap import rewrite.

The standalone discovery tests pass **11/11**. Native build, failure controls,
retained native matrices and broader runtime execution are still pending for
this change. Full-suite feature parity, service/vendor setup, complete outcome
retention and platform/build ownership remain unfinished under #66/#202/#703.
The [current discovery audit](./bun-corpus-discovery-audit.json) and its command
retain source hashes and the comparison context; the earlier audit remains
archived separately.

The full upstream CI launch profile still needs separate implementation: its
non-Node launcher configures per-test and file deadlines and reporting flags,
while ordinary Home test execution retains the default test deadlines. Native
capture currently has its existing 120-second outer file bound. These differences
remain explicit acceptance work in #703; the route audit proves discovery and
mode selection, not equivalence of every CI launch option. The two cluster
entries use script mode, following the final `spawnBunTest` strict-name check.

### Native-only verification and config correction

The first optimized build at `1d62a395b` passed **46/46 steps**. Its six
registered focused harness checks passed **5/6**: the real Node assertion control
exposed a launch error. Splitting `--config` and its path made script dispatch
select the TOML file. The launcher now uses the exact pinned CI spelling,
`--config=path`. Direct Home and pinned Bun controls both reach and fail the
intended Node assertion with that spelling. The corrected build and focused
harness verification are pending; the initial failure remains recorded.

The first native-only binary independently passed the retained ordinary routes:
HTML **145 passes / one original skip**, Blob **65**, body/stream **9,467 / four
original skips**, Headers/Response **170**, Request **24**, FormData boundary
**5**, and microtasks **2**. A separate native HTML aggregate matched **530
assertions / 145 passes / one skip**. These results cover those matrices only; issues #701 and #694 remain unresolved. Raw source integrity is unchanged: **12,990
regular files and five symlinks** match pinned Git objects and modes, with only
the previously documented expectations metadata differing.

The discovery audit accepts `--include-entries` to emit each original path and
its native/upstream mode for reproducible execution plans. The next preserved
comparison batch covers the 78 formerly omitted entries. Docker-guarded files
cannot earn Docker feature coverage on this host without an available daemon.

The separate `vm-corpus-scan.sh` triage tool now preserves one attempt per file
in permanent individual logs and a TSV containing status, source path,
signature, log path and process exit code. Automatic outer-budget retries and
log replacement are removed. Supervisor time/memory bounds are incomplete
observations, and any failure, incomplete run or empty selection makes the
scanner exit nonzero. Existing output is refused rather than overwritten.
Pinned Bun controls verified one original-deadline failure, one outer-bound
interruption and one passing test, each executed once; an overwrite attempt
was rejected with unchanged logs. This verifies scanner behavior, not Home
feature coverage. A first one-second control budget expired during startup;
that incomplete observation is retained separately from the valid controls.
The scanner's strict-name selection still is not full pinned CI discovery.

### Expanded native baseline and outcome accounting

The attached-config correction at `82156e60d` passes the optimized build
**46/46** and focused harness **23/23 steps / 6/6 tests**, independently verified
by registration metadata. Its native executable SHA256 is
`c5141c873e3e0124da9c3f7e11a22a3f771e6303247ad88099ea3e36bd2c00f5`.
The complete first-attempt comparison of all 78 formerly omitted files retained
**156 logs**: 69 files exit zero in both runtimes, four Docker guards are inactive,
four files fail only in Home, and one fails in both. No attempts were retried.
The [per-file baseline](./bun-native-newly-discovered-baseline.json) records
outcomes and log hashes; these are file observations, not 78 passing tests.

The Home-only differences are the custom 40-check HTTP script being rejected
for zero registered Bun tests, two `.mts` files classified as directories by the
CLI, and the rsbuild integration's `home create` delegation gap (issue #709).
The shared failure is a custom-CA fixture whose server certificate expired on
2026-08-25 (issue #710); TLS validation and the pinned bytes remain unchanged.
Source integrity after the whole batch still matches all 12,990 regular files
and five symlinks, with only the known expectations metadata differing.

The next candidate separates registered test cases from successful unregistered
process checks, failed file processes, original TAP file skips and comment-only
files. It preserves actual registered pass/fail counts even when the process
fails. A clean manual-assertion script can satisfy the original process-exit
contract without inventing passing test cases; inactive guards receive zero
registered-test credit. Native failure controls cover mixed registered outcomes,
manual assertions and their failures, guards, original skips and comment-only
sources. The CLI now shares the exact corpus JavaScript-extension predicate,
and the discovery audit also exercises the CLI's actual target classification.
Its build and native regression verification are pending. Complete gate outcome
retention, the CI launch profile, native create, fixture maintenance, wider
runtime failures and platform/build ownership remain open under #703/#66.

Verification after the accounting candidate was interrupted by a host restart;
those empty build logs are not successful builds. Two subsequent supervised
attempts stopped at tree-memory limits. A direct two-process `footprint` probe
identified a supervisor parser bug: it added each process header and then the
aggregate `Summary Footprint`, approximately doubling the measured tree.
The parser now accepts only PID-bearing headers. A regression using the actual
report format verifies totals and units; live positive and deliberately bounded
negative controls return 0 and 125 respectively. The default memory limit and
host-pressure checks are retained. Production and harness builds are now run
sequentially under that corrected supervisor; no original test deadline changed.

The corrected measurement also exposed a real build cost: the ordinary Home
compile command requested `-femit-docs` because `getEmittedDocs()` was called on
the installed executable while constructing the optional docs step. Documentation
now uses a dedicated artifact sharing the same root module and generated inputs;
`zig build docs` remains available. The ordinary native compiler invocation is
verified to omit documentation emission. Production, focused harness and the
explicit docs target are undergoing sequential verification with unchanged
runtime settings and test deadlines. No memory-limited attempt is a passing build.

## BroadcastChannel and MessageEvent source ownership (2026-10-09)

Home now compiles `BroadcastChannel.cpp`, `BunBroadcastChannelRegistry.cpp`,
`JSBroadcastChannel.cpp`, `MessageEvent.cpp` and `JSMessageEvent.cpp` from its
mirrored source. Generation validates each matching class header before output,
retains every unowned companion include and rejects missing or duplicate owned
sources. The external channel unity object is excluded from linking. These
sources and headers are explicit cache inputs. The shared subscriber registry
keeps weak references across threads and resolves them on the receiver's thread;
MessageEvent retains the upstream locking around variant mutation and GC visits.

The native binding target passes 22/22 steps. Four Zig binding controls and eight
generator/ABI controls pass, including 251 generator assertions. The isolated
fixture now includes its required ScriptExecutionContext unit; negative controls
check the intended rejection reason instead of accepting an unrelated missing
input. All 22 audited C++ source/header, test, helper and configuration files
match pinned Bun `4982b91e3702094330f3be3883354c52b8c01323` and retain their hashes.

The complete Debug executable passes 28/28 build steps, peaking at 5,635 MB under
an 8,192 MB tree-footprint ceiling. The rebased build also passes 28/28 steps at a measured 5,687 MB peak.
Its three-second sample records LLVM AArch64 code generation. The original six-entry Atomics/BroadcastChannel selection has
46 registered passes, zero failures/skips/TODOs and one successful Node process
check. All six captures reached verified EOF; their JUnit and raw capture hashes
validate. Six native worker/message-port lifecycle controls also pass. The combined source
after main integration repeats all six entries with the same 46 registered passes,
one Node process check and complete validated captures. Its executable SHA256 is
`d686344103f9ac639c3273a05aaa37c191349206ccf706848866879542421824`.
[Retained source and execution evidence](./bun-port-evidence/2026-10-09-native-broadcast-ownership/manifest.json)
includes both runs and all unsuccessful attempts.

ReleaseFast attempts remain unsuccessful at the selected build budgets:
3,879 and 3,855 MB observed against 3,840 MB; stripped output reached 4,186 MB
against 3,840 MB, 5,276 MB against 5,120 MB and 8,215 MB against 8,192 MB.
ReleaseSmall reached 8,391 MB against 8,192 MB. The initial PATH toolchain also
failed configuration because it lacked the required optimize enum. None of these
attempts receives successful-build credit. Debug behavior does not resolve the
[release-build memory issue (#855)](https://github.com/home-lang/home/issues/855)
or establish equivalent performance. Corpus workloads,
case deadlines and the 3,840 MB test-run budget were preserved.

This is scoped source ownership and native execution evidence. Linux, Windows,
ASAN, complete-suite execution and ownership of the remaining external bindings
and native dependencies stay open in [#810](https://github.com/home-lang/home/issues/810)
and [#66](https://github.com/home-lang/home/issues/66).

## Querystring and assertion builtin ownership (2026-10-09)

Home generates `node:querystring`, `node:assert` and `node:assert/strict` from its
mirrored TypeScript, alongside the owned URL and worker-thread modules. Each
module is mapped to the linked registry enum and embedded in the native registry;
all unowned module literal bytes are preserved. The new sources are explicit
build inputs. Querystring's upstream CommonJS helper remains part of its source;
the generator still requires complete builtin-function grammar and rejects
unresolved imports, exports and runtime require wrappers.

The querystring and assertion mirrors contained older getter access patterns.
They now match pinned Bun `4982b91e3702094330f3be3883354c52b8c01323` byte for byte:
query options, assertion error messages and constructors retain their first
observed value. The existing native URL contract file covers changing option
accessors, `assert/strict` identity and assertion message/constructor reads.
Both the parent executable's linked builtins and the newly owned sources pass
these controls. This establishes a source-alignment correction during activation,
not a newly reproduced runtime defect in the parent.

Native binding compilation passes 22/22 steps, with a 1,596 MB tree-footprint
peak. The complete stripped Debug executable passes 28/28 steps, peak 5,640 MB
under the same 8,192 MB build budget used for the preceding checkpoint. The
expanded generation/ABI suite passes 8/8 tests and 262 assertions. Changed-file
Pickier, Zig formatting and whitespace checks pass.

All 17 selected original assertion/querystring entries complete successfully:
140 registered passes, zero failures/skips/TODOs, plus seven successful standalone
process checks. All 17 captures reach verified EOF; their raw streams and
case-level JUnit evidence validate. The 24 audited source, test, helper and
configuration inputs match the pin and remain unchanged during execution.
The executable SHA256 is
`324249f24a565fabe3b3030b50bfedfee8f59df359d4ba44a0005fe671bc6957`.
[Retained source, raw captures and JUnit evidence](./bun-port-evidence/2026-10-09-owned-node-query-assert/manifest.json)
contains 116 compressed artifacts. Each decompressed hash verifies, and restoring
the 17 retained journals reproduces successful outcome validation.

This expands owned builtin source and verifies the recorded Darwin selection.
The internal assertion helpers, remaining builtins and native dependencies,
other platforms, release-build memory work in
[#855](https://github.com/home-lang/home/issues/855) and complete logical Bun
parity in [#66](https://github.com/home-lang/home/issues/66) remain unfinished.

## Events, async-context and timer builtin ownership (2026-10-09)

Home generates `node:events`, `node:async_hooks`, `node:timers`,
`node:timers/promises`, `internal/async_hooks` and `internal/async_hooks_tick`
from its own mirrored source. Together with the preceding modules, the explicit
builtin ownership manifest now contains eleven entries. Home also compiles
`NodeAsyncHooks.cpp` for async-context enablement and deferred cleanup. Its class
header must match the selected native ABI; generation checks both C++ function
signatures and preserves all unowned companion includes. The replaced external
unity object is excluded from linking. Source, headers and both native unity
inputs are explicit generation dependencies.

The event and async-hook mirrors now match pinned Bun
`4982b91e3702094330f3be3883354c52b8c01323`: `events.once()` rejects validation
and already-aborted errors through its returned promise, and TickObject init
hooks use independently removable per-instance callbacks with balanced enabled
hook tracking. The timers sources already matched the pin. Native controls cover
rejected event promises, shared callback removal/order, async-resource capture
and context propagation through timer promises and event delivery. The parent
linked builtins and newly owned sources both pass the corrected controls; this
is source alignment and activation rather than a new parent runtime defect.
The retained first control attempt had an incorrect expected error code for a
null emitter; the pinned implementation rejects with a plain TypeError.

Native binding compilation passes 23/23 steps with a 2,174 MB measured tree
footprint peak. Complete stripped Debug builds pass 29/29 steps before and after
main integration, peaking at 5,633 and 5,570 MB under the existing 8,192 MB build
budget. Generation and ABI controls pass 8/8 tests with 307 assertions, including
wrong-arity rejection for both async-context C++ wrappers. Changed-file Pickier,
Zig formatting and whitespace checks pass. Only obsolete task-owned build-cache
outputs were removed to maintain disk admission; the retained cleanup inventory
identifies those files and preserves source and execution evidence.

The eight original events, async-context and timer entries produce 202 registered
passes, zero failures or skips, and three original TODOs. The tracking entry
executes 74 context cases, including its original Home/Node subprocess comparison;
its worker-message case remains TODO. The other TODOs are direct-stream
cancellation and WebSocket client context. These TODOs receive no passing credit.
All eight captures and JUnit reports validate, and 99 audited source, fixture
and configuration inputs match the pin and retain their hashes.

[Retained source and execution evidence](./bun-port-evidence/2026-10-09-owned-events-async-timers/manifest.json)
records both corpus runs and supplementary TODO diagnostics. The integrated
executable SHA256 is
`ac88c42ab2397e28970e75b558b9109614d6e17c72da477e4b8debef5b6a37a6`.
Running the original AsyncLocalStorage file with `--todo` preserves the original
90,000 ms case deadline: direct-stream cancellation times out, and WebSocket
client delivery records `close:undefined` rather than the expected open/close
context. The WebSocket assertion also fails in an isolated name-filtered run;
Bun still classifies that case as TODO and exits zero, so this diagnostic is not
a passing result. Running the original worker-message fixture separately exits
one with `FAIL: worker message event lost context`.
The three original TODO gaps are tracked in
[#856](https://github.com/home-lang/home/issues/856). The pinned hook
implementation supports only TickObject init callbacks; other resource hooks
and execution/trigger IDs remain unimplemented. Remaining builtin helpers,
external native objects and dependencies, release-build memory work in
[#855](https://github.com/home-lang/home/issues/855), platform verification and
complete logical Bun parity in [#66](https://github.com/home-lang/home/issues/66)
remain unfinished.

## Worker and WebSocket creation-context delivery (2026-10-09)

Parent-side Worker events now run through a creation-time AsyncResource. Online,
message, message-error, error and exit handlers restore that snapshot before
emitting to user listeners, including listeners registered in another context.
Home also compiles `WebSocket.cpp`, `JSWebSocket.cpp` and `AsyncContextFrame.cpp`
from its own source. The WebSocket wrapper retains its creation context in a
GC-traced private property; native open/message/error/close delivery restores
that value and restores the previous context through a scope guard. Synchronous
user `dispatchEvent()` retains the caller's context. There is no extra native
root or native class-layout change. WebSocket headers now match the selected
pinned ABI before generation. Sources, class headers and the private helper
are explicit cache inputs.

Binding compilation passes 23/23 steps, with a 1,700 MB tree-footprint peak. The
complete stripped Debug executable passes 29/29, peak 5,657 MB under the existing
8,192 MB build budget. Generation/ABI controls pass 8/8 tests and 350 assertions.
Native controls cover creation versus listener-registration context, Worker
error/exit, WebSocket open/message/close/error, callback `this`, private metadata
visibility, restoration, synchronous dispatch and forced GC in parent and worker
VMs. Parent execution reproduces lost Worker context. The first C++ attempt
failed on cast namespace and Ref dereference syntax; corrected compilation
passes. An initial private error control incorrectly expected 1006 for an HTTP
upgrade rejection; the pinned contract uses 1002. Its callback assertion left
that diagnostic waiting, so only its exact supervised process was stopped.
The failed log and source are retained. Corrected controls terminate successfully.
Changed-file Pickier, Zig formatting and whitespace checks pass.

All 19 selected original Worker/WebSocket/async-context entries validate:
199 registered passes, zero failures/skips, one original TODO and one successful
standalone process check. The process check runs unchanged
`async-context-worker_threads-message.js`, which failed before this change.
Its tracking-suite TODO remains explicitly counted and receives no registered
passing credit. All 19 captures and JUnit reports validate. All 133 audited
test/fixture/ABI inputs match the pin and remain unchanged. The executable SHA256
is `50ed2a9c8dee92b5be2b1c2311e3a3585c58da73ee7c520e62bdd26997ae4490`.
Main integration contains only documentation and archived evidence changes;
compiled inputs remain the tested ones.

[Retained source, captures, JUnit and diagnostics](./bun-port-evidence/2026-10-09-native-async-delivery/manifest.json)
preserve the open gaps. The original WebSocket TODO now observes `close:value`
but lacks its expected open event: its `using` server is disposed inside the
run callback before awaiting the asynchronous exchange. A server kept alive
through the exchange passes context checks. That fixture stays unchanged and
its TODO assertion remains unresolved. Direct-stream probes show cancellation
never calls the underlying cancel callback, and a pending unflushed direct read
remains unsettled after reader cancellation. The original direct-stream TODO
waits for an unflushed write before reaching cancellation and does not isolate
that callback defect. ReadableStreamInternals also has older mirrored source,
including missing pinned BYOB cancellation updates; its builtin body is still
externally generated. These gaps stay under
[#856](https://github.com/home-lang/home/issues/856), with core stream builtin
ownership and cancellation tracked in
[#858](https://github.com/home-lang/home/issues/858). Remaining builtin/native
ownership, full async-hook support, release builds in
[#855](https://github.com/home-lang/home/issues/855), other platforms and complete
logical Bun parity under [#66](https://github.com/home-lang/home/issues/66)
remain unfinished.

## Core stream builtin ownership and direct cancellation (2026-10-09)

Home now regenerates 280 builtin function bodies across 21 readable, byte/BYOB,
writable, transform, encoding/compression and queuing-strategy families from its
own source. The generator validates the linked function set, arity, construction,
visibility, inline and name metadata, native dispatch and Node error IDs before
producing linkable output. It decodes and validates every interval of the
363-function source buffer, recomputes offsets and preserves all 83 unowned
function bodies byte for byte. The generated class header stays byte-identical
to the linked ABI. The external WebCoreJSBuiltins object is excluded from linking;
Home compiles the generated replacement with the selected native compiler/flags.
Sources, codegen helpers and external ABI metadata are explicit cache inputs,
and dynamic builtin loading is rejected.

The stream mirrors now include the pin's newer BYOB cancellation, promise-peek,
read-once and adapter updates. Direct reader cancellation settles the separate
pending read, discards buffered data, invokes the source cancel callback once
with its reason, receiver and creation context, and propagates callback errors.
An absent cancel callback uses the legacy direct-source close callback. Lazy
cancellation avoids pulling; reentrant cancellation cannot create a new pending
request after closure. releaseLock rejects the direct controller's pending read,
and a late pull rejection after cancellation is ignored as a closed-stream event.
Default and BYOB cancellation preserve their pinned behavior.

Binding compilation passes 25/25 steps, peak tree footprint 763 MB. The complete
stripped Debug executable passes 31/31, peak 5,628 MB under the unchanged
8,192 MB build budget. All ten generator/ABI tests pass with 818 assertions.
Native controls verify pending direct/default/BYOB reads, lazy cancellation,
reason/receiver/creation context, forced GC, synchronous and asynchronous errors,
reentrant pull, releaseLock, late pull rejection, concurrent cancellation and
already closed/errored streams. Completion requires both a zero process exit
and the final assertion marker. The parent executable reaches the supervised
120-second bound on the pending direct read and receives no passing credit. Its
first wrapper collected output only after completion, so that timeout has no
raw child capture; the later wrapper persists output directly and terminal
metadata. Changed-file Pickier, Zig formatting and whitespace checks pass.

The 18 unchanged original entries produce 9,540 registered passes, zero failures,
269 skips and three TODOs. There are 268 original React renderer-export skips
and one ASAN-only case. TODOs cover the platform-guarded pipe read and the two
original async-context stream/WebSocket fixtures. None receives passing credit.
All 18 captures reach verified EOF and their case-level JUnit validates; all
30 audited test/fixture inputs match the Bun pin and remain unchanged. The
executable SHA256 is
`20e77aa7d1ebe8d6898a43a51544dcc447a01bbce8006ff17035d0c16ff8d35b`.
[Retained source, captures, JUnit and controls](./bun-port-evidence/2026-10-09-owned-core-streams/manifest.json)
record the selected scope and all pending outcomes.

This resolves the demonstrated direct-reader cancellation defects and activates
owned stream bodies. It does not make the original unflushed-read TODO reach
cancellation or correct the WebSocket fixture's premature disposal. Optional
renderer coverage, ASAN/platform runs, all remaining core/registry builtins,
native dependencies and bindings, full async hooks, release-build work in
[#855](https://github.com/home-lang/home/issues/855) and whole-suite logical parity
remain open under [#858](https://github.com/home-lang/home/issues/858),
[#856](https://github.com/home-lang/home/issues/856) and
[#66](https://github.com/home-lang/home/issues/66).

## Complete core builtin generation and IPC listener receipt (2026-10-09)

Home regenerates all 363 function bodies in all 37 linked core builtin families,
including Buffer, CommonJS/import machinery, process/nextTick, console, glob,
peek, plugins, Bake, WebAssembly and shell. The C++ buffer, source-provider
scaffolding, constructors and initialization code are also generated from
Home's codegen. No core function body is copied from the external buffer. The
full function set is required, and generated class declarations match the
selected linked ABI after excluding the source-location banner. The output
retains the byte-identical linked header as the ABI contract. The JS-prefixed
family naming rule now follows the canonical codegen helper. Source mirrors
include the pin's newer getter, binding, module and nextTick changes.

Wrapped Zig host calls now resolve a unique Home source identity and validate
the exact host declaration, callable arity, function target, visibility and
dispatch slot; bare Zig factories stay unsupported by this incremental path.
The IPC handle-delivery export now calls the real Home implementation rather
than the removed no-op stub. Descriptor listener adoption validates a stream
socket before ownership transfer, uses the normal native poll/group lifecycle
and releases unused hostname storage. Node's NODE_HANDLE `msg` field is
snapshotted before asynchronous listen; older `message` envelopes remain
supported. A transferred Node listener stays usable after the peer closes its
original descriptor.

Native binding compilation passes 25/25; complete Debug builds pass 31/31. The
final build peaks at 5,632 MB under the existing 8,192 MB budget. Eleven ABI and
generation tests pass with 743 assertions. Native IPC controls reject a regular
file without consuming its fd, receive a Node listener in Home, serve a TCP
exchange and close it, and preserve synchronous IPC across exec. Stream
cancellation and Worker/WebSocket context controls also pass. Changed-file
Pickier, Zig formatting and whitespace checks pass.

The retained attempts include the wrong JS-family naming rejection, the missing
C linkage error, Darwin's unsupported SO_ACCEPTCONN query, the Node `msg` versus
`message` mismatch, and refused disk admission. None receives passing credit.
The final implementation uses native listen() to support bound/already-listening
stream descriptors. Only obsolete task-owned outputs were removed, with an
inventory retained. The original glob tests created an untracked fixture tree;
its generated-file inventory was retained and only those files were removed.

Both original 32-entry runs complete successfully: 908 registered passes, zero
failures, two skips and three TODOs. All captures reach verified EOF and JUnit
validation succeeds. The 78 audited pinned test/fixture files match their pin;
unchanged final inputs are verified. Original skips/TODOs receive no passing
credit. The final executable SHA256 and complete case-level results are in
[retained source and execution evidence](./bun-port-evidence/2026-10-09-complete-core-builtins/manifest.json).
Main integration contains documentation/evidence changes only.

This completes core builtin body/scaffolding generation for the recorded ABI,
not the remaining registry modules or native dependency/object graph. At this earlier checkpoint, IPC
sending lacked handle support and received net.Socket/dgram.Socket variants
remained unimplemented; listener receipt alone did not establish full IPC
or Windows parity. The next checkpoint implements the basic socket/datagram paths. Remaining send-side and received
socket/datagram variants are tracked in
[#860](https://github.com/home-lang/home/issues/860). All-platform/ASAN execution,
release memory work in [#855](https://github.com/home-lang/home/issues/855),
original pending outcomes and full logical Bun parity under
[#66](https://github.com/home-lang/home/issues/66) remain unfinished.

### Native IPC sockets and datagrams (2026-10-09)

Home now generates `node:net` and `node:dgram` from its owned sources and compiles the IPC C++ serializer bridge. `node:net` is synchronized with the pinned Bun source before ownership, with native attachment for transferred readable/writable descriptors and support for descriptor zero. Bare Zig factory dispatch validates its encoded-value adapter, source identity, declaration, wrapper and unique dispatch case.

IPC serialization transfers listeners, TCP sockets and UDP sockets through real native descriptors. The send queue owns a duplicated descriptor until acknowledgement, attaches SCM_RIGHTS only to the first positive write, resets the cursor when retransmitting, closes the duplicate on all terminal paths and releases transferred TCP ownership after ACK unless `keepOpen` is requested. Rejected handles and disconnects fail pending callbacks; failed serialization does not leave a partial queued frame. Received TCP handles attach to the native socket lifecycle, and received UDP handles adopt the native poll lifecycle.

Both original 11-suite runs validate 316 registered passes, zero failures and four original skips. All 36 audited pinned test/fixture files match. The final Debug build succeeds 31/31 steps (5,658 MB peak tree footprint under the 8,192 MB bound); generator/ABI checks pass 45 tests and 767 assertions. Eight native protocol controls pass between Node/Home and Home/Home. Controls cover listener receipt, 2 MiB envelopes, both TCP ownership modes, closing the original UDP socket before using the receiver's copy, NACK retransmission/exhaustion, messages queued behind a handle, disconnect callbacks and rejection of ordinary-file descriptors without consuming them. Raw captures, journals, JUnit, failed attempts, generated sources and immutable source snapshots are retained in the [SHA256 evidence manifest](./bun-port-evidence/2026-10-09-ipc-socket-handles/manifest.json). Targeted Pickier source checks pass; the repository-wide scan stops at its safety limit of 165,616 files. The source is [31f4be120](https://github.com/home-lang/home/commit/31f4be120).

This is a bounded IPC checkpoint under #66 and #860. Windows handle transport, cluster connection tracking, malformed/closed handles, GC/stress, complete native and registry ownership, the entire Bun suite, Release/ASAN and other-platform parity remain open. Original skips receive no passing credit.

### Native descriptor adoption state (2026-10-09)

UDP adoption now reads the existing connected peer from the kernel, retains it in native state and exposes it through Bun and node:dgram. Adoption does not reconnect the descriptor. UDP disconnect and close invalidate cached addresses and ports, so reads describe the current lifecycle rather than the endpoint cached before a transition. Failed poll registration removes every partial registration before freeing the poll data and leaves the caller's descriptor open. Platform-specific socket errors use their native error source.

TCP setup now consumes the descriptor already read and validated by SocketConfig. A getter is evaluated once, so its second result cannot replace the validated descriptor. Descriptor zero remains supported.

The native controls cover connected UDP via inherited descriptor/Bun API, node:dgram fd binding and IPC, close/cache behavior, disconnect/reconnect, TCP descriptor zero and a getter whose second result changes. The original test and fixture sources remain pinned and unchanged. The earlier IPC transfer, NACK, queued-send and ownership controls run alongside these cases.

Windows transport, cluster connection tracking, malformed/closed descriptors, asynchronous receive-adoption failure ownership, GC/stress, complete native/registry ownership, full-suite and Release/ASAN/all-platform parity remain open under #66 and #860.

Both retained original 11-suite runs validate 316 registered passes, zero failures and four original skips. All 36 audited test/fixture files match the pin. The final supervised build/test batch completes 31/31 Debug steps, all 13 native controls and 45 ABI tests / 767 assertions, at 5,656 MB peak tree footprint under 8,192 MB. The [retained source and execution manifest](./bun-port-evidence/2026-10-09-ipc-adoption-state/manifest.json) includes validated restored final reports, baselines, failed admissions, cleanup inventories and fixture limitations. Source: [6863bd9c3](https://github.com/home-lang/home/commit/6863bd9c3).

Pickier reports the same four errors and one warning in the pre-change and current dgram source; its diagnostics concern existing enum/unused parameters and quote style. They are not reported as passing lint. The preceding repository-wide file-count limit remains unresolved.

### Owned utility modules and native ICU conversions (2026-10-09)

Home now generates 30 registry modules, adding the 17 path/util/domain/punycode/diagnostics/OS/DNS and internal utility modules from the pinned source. Path, NodeValidator, NodeUtilTypesModule, MIME parameters, string width and the ANSI slice/strip/wrap group are compiled from Home. The shared ANSI headers and Unicode tables belong to Home's source graph; linked ABI headers, native dispatch and exactly-once source inclusion remain checked before generation.

The selected original ICU script exposed the parked process binding. Home now implements native ICU converter discovery and UTS #46 ToASCII/ToUnicode, including default/lenient validation, buffer growth, resource cleanup and a private per-process binding cache. The Bun pin omitted the referenced JSON fixture; the original Node v18.20.8 dependency is restored with provenance and its license. The original test code and assertions stay unchanged.

Verification: 61 ABI tests / 938 assertions; native objects 27/27; complete Debug 33/33; existing 13 IPC controls and native node-core/ICU checks pass. All 48 selected original suites complete with 1,451 registered passes, five successful process checks, zero failures, three original skips and three TODOs. All 57 audited original inputs match their pin; the separately restored Node fixture is not misrepresented as a Bun-pinned input. Skips and TODOs receive no logical passing credit. The supervised successful batch peaks at 5,643 MB under 8,192 MB. First-run ICU failure, shared-header failure, compile repairs and resource-stopped attempts are retained.

Source: [0e4319ad2](https://github.com/home-lang/home/commit/0e4319ad2). [Source snapshots, full captures, case outcomes and SHA256 evidence](./bun-port-evidence/2026-10-09-owned-utilities-icu/manifest.json).

Remaining registry/native dependency ownership, other ICU binding operations, full Bun-suite and Release/ASAN/all-platform parity remain incomplete under #66. The original diagnostics-channel TODOs and skips are not completed features.

### Native ICU streaming and public buffer transcode (2026-10-09)

The ICU process binding now owns converter creation, streaming decode, transcode, ICU error names and Unicode width, alongside ToASCII/ToUnicode and converter discovery. Converters retain ICU state in branded GC-owned native holders. Environment-free native finalizers execute directly instead of being discarded; Node-API environment finalizers retain their existing deferred behavior. Decode resolves user coercions before borrowing input storage, handles split UTF-8/UTF-16 sequences, BOM policy, fatal errors, flushing/reset and growing output buffers. Transcode uses native ICU converters with destination substitution and growth.

The original public buffer transcode test exposed its separate parked implementation. Home now owns that module-factory header and exposes a real three-argument function with Node-style input/error behavior backed by the same native ICU conversion. Factory generation derives native header roots from the selected module unity source and preserves every unowned header on the selected external source. Portable output checks reproduce the compiled factory headers and unity wrapper; the constants header differs and is not claimed byte-identical.

Verification: 63 ABI tests / 954 assertions; native objects 27/27; full Debug 33/33; expanded native ICU/core controls and existing 13 IPC controls pass. The 60 unchanged selected original suites validate 1,610 registered passes, 13 successful process checks, zero failures, three original skips and three TODOs. Checks include malformed/fatal input, shared and detached buffers, reentrant coercion, large conversion output, width and collection of 1,024 native converter holders. Original skips/TODOs receive no passing credit. The successful supervised batch peaks at 5,651 MB under 8,192 MB.

Source: [6b564310d](https://github.com/home-lang/home/commit/6b564310d). [Retained source, full captures, case outcomes and SHA256 evidence](./bun-port-evidence/2026-10-09-icu-streaming/manifest.json). First-run public transcode failure is retained without passing credit. Full binding argument coverage, platform/ICU data-version behavior, Release/ASAN, remaining registry/native dependencies and whole-suite parity under #66/#862 remain open.

### Diagnostics channel lifecycle (2026-10-09)

Active subscriptions and bound stores now retain their registered channel until the last reference is released. A finalizer checks the channel generation before deleting a same-name registry entry, so collection of an older channel cannot remove its replacement. Subscriber and store-transform errors are deferred through `process.nextTick`, preserving later subscribers and the scoped operation while delivering errors through `uncaughtException`.

The published parent fails the native active-subscription retention assertion. The changed runtime passes that regression, replacement collection, nested AsyncLocalStorage contexts, deferred error identity/order and promise tracing. Expanded native ICU/core checks also pass. The 17 unchanged original diagnostics core entries validate six registered passes, 16 successful process checks, zero failures and three original TODOs. All 17 audited source files match the Bun pin; every captured report restores and validates. The original TODO status remains unchanged and receives no passing credit. HTTP/UDP diagnostics integration entries are outside this selection.

Verification: Debug 33/33; ABI 63 tests / 954 assertions; successful supervised batch peak 5,630 MB under 8,192 MB. Targeted Pickier reports zero errors and one existing quote-style warning, reproduced in the parent source. Source: [598a38bf2](https://github.com/home-lang/home/commit/598a38bf2). [115 retained archives, execution outcomes and SHA256 manifest](./bun-port-evidence/2026-10-09-diagnostics-lifecycle/manifest.json). The runtime source bytes are unchanged by integration over the separately published TypeScript checker changes; those changes were outside this recorded native build. Complete network integration, registry/native dependency ownership, full Bun-suite and Release/ASAN/all-platform parity under #66 remain unfinished.

### Owned stream module graph and native readers (2026-10-09)

Home now generates 68 registry modules, adding the 38 connected classic/promise/Web/consumer/iterable stream modules and their primordial helpers. The Web Stream adapters and primordial helpers are restored from the Bun pin, including chunk validation, abort/cancel propagation, error causes and safe promise collection. Thirty-seven added module sources match the pin byte-for-byte; the iterable transform retains an existing lint-disable comment.

Native reader transfer and module feature dispatch now compile from Home's `ReadableStream.cpp`, `JSReadableStream.cpp` and `NodeModuleModule.cpp`. Native stream lock checks recognize the actual reader slot and detached native state. Native teardown distinguishes a real reader from the direct-stream sentinel and marks discarded cancellation promises handled. Class identity calls validate the complete linked native dispatch, including argument slots, class IDs and non-cell behavior, before generating any module artifacts. Class headers remain byte-identical to the selected ABI; three existing NodeModuleModule constructor signature adaptations are preserved for the linked JSC API.

The 257 unchanged original entries cover all 252 selected standalone stream scripts, two Node stream files and the Web Streams, compression and fetch-body files. They validate 9,238 registered passes, 252 successful process checks, zero failures and six original TODOs. All 257 test files and four shared Node helpers match the pin. Five TODOs concern `_events` fields; the sixth is the Bun.file pipe-read TODO. They receive no passing credit. The original fetch-body matrix passes HTTP/1.1 and HTTP/3, with HTTP/1 disabled for its HTTP/3 server row.

Verification: complete Debug 33/33; ABI 70 tests / 1,122 assertions; native stream-wrap, cancellation, diagnostics, ICU/core and all 13 IPC controls pass. The supervised build/test batch peaks at 5,692 MB under 8,192 MB. Targeted Pickier and Zig formatting checks pass. The initial ABI run's stale ownership-list failure is retained without passing credit; the corrected run verifies both owned output and unchanged unowned literals.

Source: [3e63eddce](https://github.com/home-lang/home/commit/3e63eddce). [1,769 retained archives, compiled generated output and SHA256 evidence](./bun-port-evidence/2026-10-09-stream-module-graph/manifest.json). All 257 reports restore and validate. The three new native source bodies in the compiled output match Home's sources; early preflight output is recorded separately. Runtime source bytes remain unchanged across integration over the separately published TypeScript documentation/evidence. Remaining registry/native dependencies, original TODOs, complete Bun-suite and Release/ASAN/all-platform parity stay open under #66/#858.

### Filesystem, process and test lifecycle (2026-10-10)

Home generates 80 registry modules, adding the filesystem binding/copy/glob/stream/watch/watchfile graph, child_process, cluster and node:test. Filesystem and process sources are aligned with the Bun pin; the node:test module includes its current mock tracker and now waits for callback-style completion. Test-runner shutdown dispatches normal VM exit handlers, so original cleanup and `mustCall` checks execute. This exposed two previously reported passing files whose callbacks had never run; both pass after fixing callback completion.

Native watcher coalescing now follows the shipping Rust implementation rather than the stale Zig reference: only identical path/type pairs are suppressed within the short window. POSIX and Windows use the same state implementation, tested with signed/unsigned timestamps; twelve original watcher failures clear without changing their delays or assertions. URL path conversion preserves distinct scheme/path/host error codes. Startup ignores SIGPIPE/SIGXFSZ, allowing writes to report their real errors. An IPC-specific uSockets wrapper preserves fatal write errno instead of representing it as backpressure; queued callbacks retain that transport error.

The generated promise checks use the pin's current status helpers, replacing removed WebKit internal-field intrinsics. Generation rejects those removed intrinsics before output. The original child-process suite exposed a parser crash through async-iterator body conversion. The native control reproduces it in the saved parent and now passes fulfilled, pending and rejected iterator paths. A discarded direct-pull notification promise is marked handled while the reader still receives the original rejection; the extra unhandled rejection is also reproduced in the selected Bun control.

All 499 unchanged original filesystem, child-process and cluster entries complete: 996 registered passes, 447 successful process checks, zero failures, 51 registered skips, five TODOs and 13 upstream-skipped files. Skips and TODOs receive no passing credit. All 499 audited test sources match the pin. All six native regression groups pass, including the 13 IPC controls and worker/filesystem shutdown. Complete Debug build: 33/33, 5,637 MB peak under 8,192 MB; final test batch: 715 MB under 3,840 MB.

The host-side generator/ABI rerun is **not passing**: the installed Bun host loses child captures inside bun:test, and the selected Bun artifact reports `posix_spawn` EBADF there. Standalone generator invocations still print the expected ABI rejection. Minimal controls and debugger traces are retained; these failures are not reported as green checks. An earlier ABI run passed 70 tests / 1,155 assertions, but its log filename was reused during investigation; the retained final host failure is authoritative for that gate.

Source: [482ea58d2](https://github.com/home-lang/home/commit/482ea58d2). [8,313 retained archives, compiled output and SHA256 evidence](./bun-port-evidence/2026-10-10-filesystem-process-lifecycle/manifest.json). All 499 final reports restore and validate. Earlier watcher failures, partial repairs, parser crash, rejected-promise failure and callback failures remain in the evidence without passing credit. Runtime source bytes are unchanged across integration over benchmark/documentation commits. The host ABI gate, remaining registry/native dependencies, original pending outcomes, complete Bun-suite and Release/ASAN/all-platform parity remain unfinished under #66.


### Test discovery descriptor ownership (2026-10-10)

Broad test discovery retained every directory handle in the resolver cache. A raised NOFILE limit permitted more than 10,239 descriptors, but Darwin's posix_spawn file actions reject descriptors above that limit. This explains the earlier missing-capture/EBADF gate: relative arguments scan the codebase; absolute file arguments avoid that scan. The saved Home parent fails a new 11,000-directory regression with EBADF. Its unchanged absolute-path ABI control passes 70 tests, serving only as diagnosis.

Discovery now queues directory paths and closes each handle after reading its entries. Symlink classification also avoids retaining handles. Each directory read resets iterator state, and cache hits revisit their stored entries; repeated/overlapping roots still run each selected test once. Existing filters, package excludes, original assertions and deadlines are unchanged. The regression verifies real child stdout/stderr with all three stdin modes, cached roots and symlink discovery.

The repaired Home passes the original relative-path generator/ABI invocation: **70 tests, 1,158 assertions, zero failures**. All seven native regression groups pass, including the 11,000-directory control and the existing 13 IPC controls. Three unchanged pinned CLI suites (path ignores, no-test exit behavior and filter lifecycle) validate **16 registered passes, zero failures, no skips or TODOs**. Debug build: **33/33**, peak **5,684 MB** under **8,192 MB**; final test batch peaks at **545 MB** under **3,840 MB**. Targeted Pickier and Zig formatting checks pass.

Source: [f5173883a](https://github.com/home-lang/home/commit/f5173883a8206eae80900d8ae14dea0f4518e9d6). [58 retained archives and SHA256 evidence](./bun-port-evidence/2026-10-10-test-discovery-descriptors/manifest.json) preserve the failed parent, relative-path gate failure, absolute-path control, build and final runs. All three final reports restore and validate. This supersedes the earlier red **Home** ABI gate under #865. External Bun binaries were not rebuilt by this change. Full-suite parity, remaining registry/native dependencies, original pending outcomes and Release/ASAN/all-platform verification remain open under #66.


### Crypto/compression module ownership and operation contracts (2026-10-10)

Home now generates **90 explicit registry modules plus the internal test adapter**. Ten additional modules cover node:crypto, node:zlib, node:zlib/iter, shared promisification, and the six legacy stream entry points. Their native dispatch IDs remain those of the linked ABI. Home also compiles JSStringDecoder.cpp in its selected native translation unit and owns the StringDecoder module factory. Generation compares the complete class header, rejects missing/duplicate source ownership, and requires exactly one Buffer and StringDecoder factory include before writing output. Zlib and StringDecoder source behavior matches the pin's getter/close/allocation handling and signed-offset validation.

The original crypto suite exposed a generation error: keepNames belongs inside Bun.build's minify object. Correcting that configuration preserves public factory names across the owned graph. The SHAKE capability bridge now inspects the real hasher algorithm instead of returning false from a native stub, allowing zero/custom output lengths and copied hash state. Streaming signing and verification validate key capabilities: EdDSA requires the one-shot message APIs, and key-agreement-only schemes have no signature operation. Unsupported requests report the backend operation contract before unrelated RSA controls run; valid signatures still execute through the backend.

The forced-drain callback helper now enters an event-loop scope and restores it on success and exception without a second implicit drain. Nested Debug callback scopes retain their parent state until the outer exit. The initial full zlib run hit a callback-accounting panic; a direct diagnostic after the name/crypto repair already passed before the scope change, so that initial panic is not claimed to reproduce in every context. The callback audit independently found the missing boundary and single-slot nested restoration defect.

The complete **193 unchanged original entries** validate **1,357 registered passes and 147 process checks, zero failures**, with **24 registered skips, one TODO, three skipped files and 16 comment-only entries** receiving no passing credit. The selection includes complete crypto/compression suites, standalone Node fixtures, string-decoder fuzzing, promisification and compression iterator coverage. All **ten native groups** pass, including async compression buffer lifetime and worker shutdown during compression and crypto jobs. The expanded generator/ABI gate passes **74 tests / 1,220 assertions**. Debug build: **34/34**, peak **5,658 MB** under **8,192 MB**; complete test batch: **2,383 MB** under **3,840 MB**. Targeted Pickier, Zig formatting and scoped whitespace checks pass.

Source: [d1843551a](https://github.com/home-lang/home/commit/d1843551add7444a719228aab6595e1d76f4184b). [3,785 retained archives, source/generated captures and SHA256 evidence](./bun-port-evidence/2026-10-10-crypto-compression-modules/manifest.json) preserve the first four-file failure, the repair's remaining key-agreement failure, successful builds and final execution. All 193 completed reports restore and validate. Every selected test matches the pin; 1,796 audited shared helpers/fixtures match, while four pre-existing URL/ICU differences outside this selection are recorded. Supported runtime metadata flags are applied; unapplied Node/V8 metadata flags receive no feature-parity credit. Runtime/build source bytes remain unchanged across integration over unrelated TypeScript changes. Full-suite, remaining registry/native dependencies, original pending outcomes and Release/ASAN/all-platform verification remain open under #66/#513/#516/#587.


### HTTP/TLS module graph and incomplete full-scope verification (2026-10-10)

Home generates **112 explicit registry modules plus the internal test adapter**, adding 22 connected HTTP/HTTPS/HTTP2/TLS and internal modules from the pin. The native NodeHTTP and NodeTLS sources now belong to Home's selected translation unit, with complete header comparisons and missing/duplicate ownership checks. The generator lowers named-export namespaces while preserving aliases, identity and enumerable properties; it validates scoped Zig factories such as SecureContext's js.getConstructor against the linked encoded-value adapter. Original test source hashes match the pin.

The original 10 MiB subprocess → HTTP → stdout/stdin fixture exposed premature process exit. Native I/O queued nextTick stream work after the last referenced handle paused, and liveness was checked before that work ran. The event loop now drains this work after polling; the unchanged pipeline validates the expected SHA1 and complete payload. The expose_gc spelling enables the real GC API. HTTP2 streams capture their own AsyncResource context, preserve it during event/write delivery, account buffered payload through writable state, and deliver write completions after write returns. The original async-local-storage, buffer-size, drain and writable-property failures clear. The default stream weight is 16.

Publication-source checks pass **18 native groups**, **81 generator/ABI tests / 1,332 assertions**, and **34/34 Debug build steps** (5,660 MB peak under 8,192 MB). The complete original Bun HTTP2 suite validates **287 passes, zero failures and six original skips**. Targeted Pickier, formatting, whitespace and documentation portability checks pass. These narrower green results do **not** establish complete HTTP/TLS parity.

The retained combined audit covers **893 unchanged original entries** and reports **709 registered passes, 752 process checks, two registered failures and 69 failing files**. **13 registered skips, 20 TODOs and 22 skipped files receive no passing credit.** Remaining real failures include internal HTTP2/core/util/Undici modules and binding controls, wire/state/error behavior, and TLS callbacks/CA handling. They remain open under #867/#532/#66. The broad final run temporarily used the Node range-message spelling; publication-source reruns supersede affected initial failures and the complete Bun HTTP2 file after restoring Bun's established wording. Two original fixture families require contradictory error strings for the same invalid close call; #868 preserves that conflict without filename-sensitive behavior or test edits.

The single-buffer backpressure fixture deliberately allocates **4 GiB** and documents cloning most/all of it. It cannot fit the ordinary 3,840 MB ceiling. The direct pinned Bun control passes at **12,288 MB** tree footprint; Home's separate corpus coordinator passes at **12,303 MB** under a documented **12,800 MB** isolated ceiling with the host-pressure guard retained. Its allocation, assertion and 120,000 ms case deadline are unchanged. Lower-bound guard stops and refused launches are retained without passing credit. Ordinary files remain under their regular resource profile.

Seven pre-existing fixture differences are recorded. The two literal users of the previously renewed HTTP certificate files are outside this selection, but no blanket transitive fixture-identity claim is made. Paired pinned Bun/Node controls return the current bun.sh certificate without an OCSP URI, while an original TLS assertion requires that URI; no field is fabricated and the failed assertion is not credited. Cache pruning caused a missing-object rebuild failure; manifests/logs are retained and a cache-invalidation rebuild succeeds.

Source: [b2ad7e9cb](https://github.com/home-lang/home/commit/b2ad7e9cbc280d05ea7ab713fe3e3680488e5d0c). [11,376 retained archives and SHA256 evidence](./bun-port-evidence/2026-10-10-http-tls-module-graph/manifest.json) preserve initial failures, interrupted journals, repair stages, exact generated/source captures and the latest per-file source stage. All archives verify, and all **893 authoritative reports restore with their recorded validator outcomes, including failures**. Source bytes remain unchanged across main integration. Full Bun-suite, remaining native/registry ownership, original pending outcomes and Release/ASAN/all-platform verification stay unfinished.


### HTTP/2 settings acknowledgement and flow-credit state (2026-10-10)

Native flow credit is now bounded and rebased when replenished, retaining negative stream debt after an initial-window reduction until valid credit restores it. Peer initial-window changes apply a signed delta to streams; they do not rewrite connection credit. setLocalWindowSize changes the connection allowance without changing stream settings. Public receive/remote-window counters report their real respective state. These corrections follow [RFC 9113 flow control](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.2).

Each submitted SETTINGS frame retains its standard/custom values in a FIFO snapshot. ACKs consume the actual submitted update, and additional ACKs cannot redispatch current settings. Received custom values are retained only for requested peer identifiers and exposed through real numeric JavaScript properties. Validation stages values before committing them. Pending receive limits retain the valid in-flight allowance until the corresponding update is acknowledged.

JavaScript settings callbacks are matched to submitted updates, including the initial no-callback settings entry, instead of all resolving on the next localSettings event. Pending-state flags reflect the remaining queue. Graceful close waits for outstanding settings work; explicit destroy or transport failure cancels callbacks with an error. Earlier custom-setting, callback-order and graceful-lifetime failures are retained.

Verification passes **nine unchanged original valid conformance files / nine process checks, zero failures, no skips or TODOs**, **seven selected native regression groups**, **four source-level state tests**, and **81 generator/ABI tests / 1,332 assertions**. The new native regression checks ordered updates, filtered custom settings, independent connection windows and repeated complete transfers. Debug build: **34/34**, peak **5,659 MB** under **8,192 MB**; original conformance peaks at **175 MB** under **3,840 MB**. Pickier, formatting, whitespace and documentation portability checks pass.

Source: [94d3f471b](https://github.com/home-lang/home/commit/94d3f471be1549b669c1dcfea6cbdff0f290eb26). [250 retained archives and SHA256 evidence](./bun-port-evidence/2026-10-10-h2-settings-window-state/manifest.json) preserve source/generated captures, build failures, failed earlier conformance, disk refusals and superseded generation. All nine final reports restore and validate. Verification covers valid protocol exchanges and source-level defensive bounds; adversarial wire reproduction was not performed. This checkpoint does not establish that the previous 893-entry or complete Bun suite passes. Internal HTTP2/Undici, remaining wire/state/TLS behavior, conflicting original assertions (#868), and Release/ASAN/all-platform verification stay open under #66/#867.


### Readline, terminal and performance module ownership (2026-10-10)

Home owns six additional registry modules: readline, readline promises, TTY, internal TTY helpers, performance hooks and the event-loop-delay wrapper. The generated unity objects compile Home's histogram implementation, constructor/prototype and process TTY binding. All selected class headers are compared byte-for-byte with the linked native ABI and participate in generation cache invalidation. Thirteen of fourteen selected implementation/header files match the Bun pin exactly; the histogram source uses `std::numeric_limits<double>::quiet_NaN()` for two empty-histogram returns because the native headers suppress the `NAN` macro. Total ownership is **118 registry modules plus the internal test adapter**.

The final unchanged upstream selection validates **31 files, 130 registered passes plus 24 process checks, zero failures, no skips or TODOs**. It covers Node and Bun readline, promises, cursor/input/history behavior, terminal streams, histograms, actual event-loop-delay samples, and net/HTTP performance observers. The inherited `TERM=dumb` run retains **25 registered failures and seven skipped files**: readline intentionally disables cursor/completion behavior in that environment, and seven upstream scripts explicitly skip it. The final run uses `TERM=xterm-256color` without editing assertions, fixtures or deadlines. Seven existing native regression groups also pass.

Both the installed host-tool and final Home ABI gates pass **89 tests / 1,406 assertions, zero failures**. Home ABI peak is **489 MB** under **3,840 MB**. Older host Bun loses child stderr during relative test discovery; direct generator rejection and newer-host controls are retained, consistent with the earlier descriptor-discovery audit. The outer 240-second ABI run is incomplete and receives no passing credit; the complete run uses a 600-second outer budget with unchanged case deadlines. Debug build passes **34/34**, peak **5,876 MB** under **8,192 MB**; final conformance peaks at **203 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass.

Source: [7abdd14bd](https://github.com/home-lang/home/commit/7abdd14bd). [384 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-readline-performance-graph/manifest.json); all 31 final reports restore successfully. Build failures, host capture failures, incomplete ABI run and disk refusal remain without passing credit. [#869](https://github.com/home-lang/home/issues/869) tracks actual utilization/timing counters, resource timing APIs and independent delay-monitor ownership. Remaining registry/native dependencies, full Bun-suite parity and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### VM, engine diagnostics and inspector profiling ownership (2026-10-10)

Home owns seven additional registry modules: VM, V8 compatibility, console, tracing, REPL, inspector and inspector promises. The VM context, Script, module, SourceTextModule and SyntheticModule implementations compile together with the native inspector profiler. All selected class headers participate in exact ABI validation and cache invalidation; the private Script fetcher header is generated from Home. **Twenty selected implementation/header files match the Bun pin exactly.** Total ownership is **125 registry modules plus the internal test adapter**.

The unchanged original selection validates **77 files, 62 registered passes plus 70 process checks, zero failures, skips or TODOs**. Coverage includes context property forwarding, descriptors/proxies, Script/cache behavior, ordinary module linking/evaluation and async graphs, source URLs, inspector profile structure, serialization and console behavior. This is ordinary conformance coverage, not proof of complete VM parity. All seven existing native regression groups pass. Both host and final Home ABI gates pass **101 tests / 1,512 assertions, zero failures**; Home ABI peak is **412 MB** under **3,840 MB**. Debug build passes **34/34**, peak **5,658 MB** under **8,192 MB**; initial and additional conformance peak at **219 MB** and **185 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass.

Source: [5808f4149](https://github.com/home-lang/home/commit/5808f4149c38a6de4f63a068c045db5aea9e7818). [447 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-vm-inspector-graph/manifest.json); all 77 final reports restore and validate. Disk-guard refusals receive no test credit. Obsolete cache outputs were removed after terminal builds, keeping the newest native objects and invalidating discarded-output manifests. No source assertions, fixtures or deadlines were changed.

Pinned inspector lifecycle, tracing and REPL still include unfinished behavior; module ownership is not feature-completion credit. [#428](https://github.com/home-lang/home/issues/428) retains inspector lifecycle work. [#870](https://github.com/home-lang/home/issues/870) tracks real per-context VM memory accounting: the pinned shape currently duplicates whole-heap ranges. Remaining registry/native dependencies, complete Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### Fetch/WebSocket adapters, cluster/assert dependencies and abort propagation (2026-10-10)

Home owns eighteen additional registry modules: the five fetch/WebSocket adapters, internal assertion/diff/call-tracker helpers, abort listeners, buffer, cluster worker/primary/child/round-robin code and FIFO/list/queue dependencies. NodeFetch and Undici native factories compile from Home, together with native EventTarget registration/dispatch and registered-listener cleanup. All selected linked class headers remain byte-identical and participate in ABI/cache validation. **Twenty-five of twenty-eight selected implementation/header files match the Bun pin exactly**; three native event sources implement propagation resistance. Total ownership is **143 registry modules plus the internal test adapter**.

The original add-abort-listener file initially reported seven passing cases but exited with a `common.mustCall()` mismatch: `stopImmediatePropagation()` prevented its listener from executing. Node `addAbortListener()` now supplies the internal resistance symbol; native registration records that flag without changing linked class layouts. Dispatch skips stopped ordinary listeners while retaining resistant listeners. Once, explicit removal and destruction clear the registration metadata, retaining callback identity and ordinary DOM propagation. A native regression covers capture/bubble phases, once delivery, repeated disposal/add-remove cycles, already-aborted signals and ordinary targets.

Final unchanged upstream verification validates **56 files, 279 registered passes plus 31 process checks, zero failures, skips or TODOs**. This includes complete selected Bun assertion/cluster and fetch/WebSocket adapter files, Node cluster/IPC/call-tracker originals, and five additional EventTarget/AbortSignal files. All **eight native groups** pass. Final Home ABI passes **111 tests / 1,637 assertions**, peak **403 MB** under **3,840 MB**. Debug build passes **34/34**, peak **5,641 MB** under **8,192 MB**; original batches peak at **242/175 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass.

Source: [9a78bf246](https://github.com/home-lang/home/commit/9a78bf246a92791e4ed18e41acc870c372021655). [638 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-adapters-cluster-assert/manifest.json); all 56 final reports restore and validate. The initial process failure, test-side enum/source-path mistakes, interrupted gates and native compile failures remain without final passing credit. Cache cleanup follows terminal builds, keeps the newest native objects and invalidates discarded-output manifests. Assertions and case deadlines are unchanged; this batch makes no fixture edits.

Pinned cluster `SCHED_NONE` remains unfinished under [#431](https://github.com/home-lang/home/issues/431). Green adapter files do not establish imported Node internal-Undici/HTTP2 parity under [#867](https://github.com/home-lang/home/issues/867). Remaining registry/native dependencies, complete Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### SQL, SQLite and FFI ownership with complete corpus journals (2026-10-10)

Home owns nine additional registry modules: SQL, SQLite, FFI and the six shared SQL/error/query/adapter modules. The pinned SQL code centralizes connection/query/transaction lifecycle logic in the shared adapter module, so the graph is ported together. SQLite's statement implementation compiles as a Home-owned standalone object; its old external object is excluded from linking. The native FFI class compiles in the owned unity object. Both class headers are checked against the selected linked ABI and included in generation cache invalidation; SQLite private binding headers are generated from Home. **All fifteen selected implementation/header files match the Bun pin exactly.** Total ownership is **152 registry modules plus the internal test adapter**.

A legacy corpus filename whitelist bypassed coordination for SQLite and other VM-service files. Those direct executions printed passing tests but retained no journal. The obsolete whitelist and routing branch are removed: corpus files use the existing full-VM coordinator and its complete process, output and source-integrity contract. Explicit child VM dispatch still precedes coordination to avoid recursive launches. The native CLI regression verifies actual complete journals for the two original SQLite files. Its first environment attempt mistakenly used `"0"` for presence-based flags; the corrected regression leaves the flags unset without changing runtime flag semantics.

Final unchanged original verification validates **nine files, 488 registered passes, zero failures, ten upstream skips and no TODOs**. It includes the full selected SQLite adapter/query/URL, SQL helper-validation/environment, SQLite column/timezone, and FFI compile/error/view-source files. PostgreSQL/MySQL validation in this selection needs no live database. All **eight native groups** pass. Final Home ABI passes **114 tests / 1,785 assertions**, peak **482 MB** under **3,840 MB**. Debug build passes **35/35**, peak **5,641 MB** under **8,192 MB**; final original run peaks at **793 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass.

Source: [03cea9c8f](https://github.com/home-lang/home/commit/03cea9c8f7e01acc5c594a97772f16578623b8a5). [161 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-sqlite-sql-ffi/manifest.json); all nine final reports restore and validate. Missing-journal attempts, the disk guard stop/refusals, cache cleanup and the test-side environment mistake remain without final passing credit. Cache cleanup follows terminal builds and preserves newest native outputs; retained manifest restoration reuses completed native steps while changed main source invalidates its executable naturally. No original assertions, fixtures or deadlines changed.

The ten upstream FFI skips are not passing feature credit. [#205](https://github.com/home-lang/home/issues/205) remains open for the wider SQL corpus, live PostgreSQL/MySQL lifecycle and service behavior. Remaining registry/native dependencies, complete Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### Complete pinned JS registry ownership and WASI memory identity (2026-10-10)

Every JS registry module at the Bun pin is now Home-owned: **157 of 157 modules, zero missing/extra identities**, plus the separately verified internal test adapter. This batch adds the missing async-context-frame source, internal X509/debugger/HTML modules and WASI. Native X509 implementation, constructor and prototype compile together with byte-identical linked headers and complete generation cache dependencies. Ten of eleven selected implementation/header files match the pin exactly; WASI contains the state repair below. Generation validates the complete linked JS registry set before producing artifacts, rejecting omissions, extras and duplicate identities. A drift regression introduces a future linked identity and verifies rejection before output.

The valid WASI regression found that replacing `WebAssembly.Memory` kept a DataView pointing at the previous module's buffer. `refreshMemory()` now also compares buffer identity, covering replacement and growth. The final regression executes the original valid hello-world wasm fixture, verifies argument/environment writes, checks the previous memory remains unchanged and exercises memory growth. The initial failed replacement-memory run remains retained.

Final unchanged original verification validates **nine files, 22 registered passes plus six process checks, zero failures, skips or TODOs**: X509/subclass/TLS, HTML entry/manifest and ordinary async-local-storage files. All **nine native groups** pass. The full ABI gate passes **122 tests / 1,856 assertions**, peak **494 MB** under **3,840 MB**. Its runtime binary predates the one-line WASI repair; final-binary generation/grammar and inventory rejection controls additionally pass **two tests / 596 assertions**. The repaired Debug build passes **35/35**, peak **5,646 MB** under **8,192 MB**; final original run peaks at **279 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass.

Source: [089c4b281](https://github.com/home-lang/home/commit/089c4b28187d96d607a87177a81b862fbc9e4fbb). [128 retained archives, registry inventory, source and SHA256 evidence](./bun-port-evidence/2026-10-10-registry-completion/manifest.json); all nine final reports restore and validate. Original assertions, fixtures and case deadlines are unchanged.

Registry ownership does not establish API completion or complete native dependency ownership. The pinned async-context-frame facade still reports enabled while `current()` returns undefined; actual frame identity/lifetime semantics remain [#871](https://github.com/home-lang/home/issues/871). Broader WASI, debugger/HTML, other native dependency and API gaps, complete Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### AsyncLocalStorage run/exit lifecycle restoration (2026-10-10)

The previous `run()` cleanup indexed the callback's final active context. Calling `disable()` inside the callback could remove that context and throw from cleanup; running a previously disabled instance could also leave its store active after return. `run()` now saves and restores the actual outer snapshot in `finally`, regardless of callback context mutation. Callback validation happens before state mutation. `exit()` executes directly for disabled instances; otherwise it suppresses the current store during the callback and restores the outer context and enabled state, preserving other storage instances.

The retained parent baseline crashes after disable within run, and the new native regression fails on the earlier first-run store leak. The repaired baseline produces the same lifecycle rows as the local Node control. The native regression covers nested stores/exit, thrown callbacks, enterWith replacement, disabled state, callback validation, promise propagation, captured snapshots and AsyncResource behavior. Node's async-hooks backend passes that control; its newer frame backend differs by retaining captured stores after disable. This difference is recorded, not treated as universal parity evidence.

Fourteen unchanged originals validate **37 registered passes plus ten process checks, zero failures/skips and two upstream TODOs**, covering complete selected Bun async storage/thenable/resource files and Node storage, stream-finished and HTTP2 originals. All **ten native regression groups** pass. Final-binary generation/grammar/inventory controls pass **two tests / 596 assertions**. Debug build passes **35/35**, peak **5,645 MB** under **8,192 MB**; original conformance peaks at **185 MB** under **3,840 MB**. Pickier and whitespace checks pass. No original assertions, fixtures or deadlines changed.

Source: [a3f36dcd0](https://github.com/home-lang/home/commit/a3f36dcd0727284fcd716b39fe848441725645e3). [108 retained archives, failed parent and final journals with SHA256 evidence](./bun-port-evidence/2026-10-10-async-storage-lifecycle/manifest.json); all fourteen final reports restore and validate. TODOs are not passing feature credit. Actual internal frame materialization remains [#871](https://github.com/home-lang/home/issues/871). Remaining createHook/native API gaps, complete Bun-suite and Release/ASAN/all-platform parity remain open under [#66](https://github.com/home-lang/home/issues/66).


### Async exit continuation isolation and retained frame experiment (2026-10-10)

`AsyncLocalStorage.exit()` previously suppressed the store only through its disabled flag while leaving the outer context in the engine slot. After exit restored the flag, promises/nextTick/timers created inside its callback could see the outer store again. Exit now installs a cloned context without its own storage entry during the callback, preserving other storage entries; it restores the actual outer context afterward. The saved previous verified binary fails the native promise assertion, while the repaired binary and local Node control pass. The native regression checks all three scheduling paths, other stores and outer restoration.

Native callback calls also avoid the callable-data fast path for captured wrappers, even when the tracking flag is disabled. Wrappers must be unwrapped before callable data is inspected. This defensive source correction is not claimed as the resolution of the separate frame-integration termination below.

Fourteen unchanged originals validate **37 registered passes plus ten process checks, zero failures/skips and two upstream TODOs**. All **eleven native groups** pass; final generation/grammar/inventory controls pass **two tests / 596 assertions**. Debug build passes **35/35**, peak **5,642 MB** under **8,192 MB**; original conformance peaks at **175 MB** under **3,840 MB**. Pickier and whitespace checks pass. No original assertions, fixtures or deadlines changed.

Source: [b3583cb7f](https://github.com/home-lang/home/commit/b3583cb7fbbecc3c37595fb3f169283de7d53c0c). [196 retained archives, saved-binary failure and final journals with SHA256 evidence](./bun-port-evidence/2026-10-10-async-exit-continuations/manifest.json); all fourteen final reports restore and validate. TODOs are not passing credit.

The attempted Map-backed internal-frame integration remains unresolved after native termination. Its source and failure evidence are preserved under the evidence's `raw/experimental-source/` paths, and that implementation is not shipped. The existing context transport remains in production. [#871](https://github.com/home-lang/home/issues/871) stays open for actual internal frame materialization and lifetime semantics. Remaining createHook/native API gaps, complete Bun-suite and Release/ASAN/all-platform parity remain open under [#66](https://github.com/home-lang/home/issues/66).


### Independent performance delay monitors and weak lifetime (2026-10-10)

`monitorEventLoopDelay()` previously returned one global histogram and shared enable/disable/resolution state. Each call now creates its own histogram and state. Native timers are per-monitor records held through passive JSC weak handles, rather than a singleton raw JS value. The native Weak source is Home-owned and supports its existing `None` handle kind without a finalizer callback. Collection sweeps run at the event loop's weak-reference release point and before new monitor admission; timer retirement and VM/isolation/worker exit cleanup release every record and weak handle. Histogram class layouts remain unchanged.

Sampling records actual elapsed intervals starting at enable. Disabling/re-enabling preserves prior histogram data; disabling one monitor leaves the others sampling. Resolution transport uses int64 and retains safe-integer validation rather than truncating valid inputs through int32. The performance facade also delegates `clearResourceTimings()` to the existing native API; this forwarding is not completion credit for the remaining resource-timing implementation.

The previous binary fails the new independent-identity regression. Final native checks verify separate states/counts, actual sample publication, retained data, maximum valid resolution, validation, enabled-monitor process drain and natural worker shutdown. Collection checks use isolated modules and require all twenty enabled histograms to collect at each of short and maximum resolutions. Earlier combined-scope assertions retained targets; separate controls collected all short monitors, and the strict isolated final checks pass. Those failed attempts remain retained without claiming their assertions were independently cleared.

Eight unchanged originals validate **48 registered passes plus four process checks, zero failures, skips or TODOs**. All **twelve native regression groups** pass. Final generation/grammar/ownership controls pass **three tests / 607 assertions**, peak **364 MB** under **3,840 MB**. Final Debug build passes **35/35**, peak **5,641 MB** under **8,192 MB**; final original conformance peaks at **202 MB** under **3,840 MB**. Pickier and whitespace checks pass. No original assertions, fixtures or case deadlines changed.

Source: [42af1d45e](https://github.com/home-lang/home/commit/42af1d45e2e2ff1864757feb480f97a79863db19). [145 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-performance-monitors/manifest.json); all eight final reports restore and validate. Initial singleton failure, compile diagnostics and collection controls remain visible. [#869](https://github.com/home-lang/home/issues/869) stays open for actual utilization/startup counters and full resource/observer semantics. Remaining native/API gaps, complete Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).


### Native factory headers, Buffer implementation and dispatch ownership (2026-10-10)

All **twelve native module factory headers** selected by the linked `NativeModuleImpl.h` now execute from Home-owned copies. Generation validates every header occurs exactly once and rejects an unowned future header; missing/duplicate checks cover the complete inventory. The factory bodies include process/constants/JSC/test/Bun exports and the existing Buffer/StringDecoder factories. Home's working buffer.transcode routing remains intact. Native module unity source is now fully Home-owned, including terminal and object-module generation.

The standalone Buffer implementation, its encoding/list helpers and JS2Native dispatch compile from Home. Buffer's linked class header and helper/module headers are byte-checked and included in generation cache dependencies. The dispatch header preserves its body, wrapper signatures and numeric IDs byte-for-byte; its factory includes resolve to the same owned headers. This removes the duplicate NodeModule declaration found when the external dispatch still selected a separate header copy. Standalone Buffer compilation adds an explicit extern-template declaration for typed-array ClassInfo instantiated in the linked JSC library. Twenty-one of twenty-three selected files match the pin exactly; the two differences are this declaration and the existing Home transcode route.

Thirty unchanged ordinary originals validate **106 registered passes plus 24 process checks, zero failures, skips or TODOs**, covering Buffer numeric/encoding/copy/slice APIs, StringDecoder and TTY behavior. All **thirteen native groups** pass, including export identity/constants, actual Buffer operations, decoder/transcode and terminal controls. The changed ownership/grammar/factory inventory gate passes **25 tests / 803 assertions**, peak **368 MB** under **3,840 MB**. Debug build passes **36/36**, peak **5,653 MB** under **8,192 MB**; original conformance peaks at **2,109 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass. No original assertions, fixtures or case deadlines changed.

Source: [ca7e63ce4](https://github.com/home-lang/home/commit/ca7e63ce48f49e39b136610c52aa169504a95681). [222 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-native-factories-buffer/manifest.json); all thirty final reports restore and validate. Earlier generator unit/path mismatch, unchanged-deadline expiration, duplicate declaration, include-path and template diagnostics remain without final passing credit. Cleanup preserved the installed Home executable and removed only duplicate generated aliases during compilation.

This checkpoint proves factory/source execution ownership and ordinary conformance, not all Buffer behavior or complete native dependency ownership. Remaining native/API gaps, complete Bun-suite and Release/ASAN/all-platform parity remain open under [#66](https://github.com/home-lang/home/issues/66).


### Process bindings, truthful FIPS state and OS contracts (2026-10-10)

Six native process-binding implementations and headers compile from Home: Buffer, constants, FS, HTTPParser, natives and UV. Constants/UV use standalone owned objects; the others replace their selected sources in the existing unity object. All twelve selected source/header files match the Bun pin exactly, with complete header ABI and cache validation. The pinned FS/natives bindings still include unfinished behavior; ownership is not API-completion credit.

`process.binding('config').fipsMode` now queries the linked crypto backend instead of returning true unconditionally; pointer width derives from the actual target. Config and X509 binding objects use private per-process caches, preserving identity across calls/GC without changing linked layouts. The previous binary fails the FIPS regression; the final native state regression passes.

OS priority functions validate PID/priority type and integer ranges before system calls. Permission failures follow libuv's EACCES contract and use the set-priority syscall label. `userInfo()` propagates option getters and supports buffer encoding, while native account data comes from libuv's passwd lookup rather than USER/HOME/SHELL environment values. Native checks verify account data remains unchanged when those environment values are replaced. Account IDs convert explicitly to JS numbers; failures use libuv's named SystemError information. Initial priority/getter originals are repaired.

The full fourteen-file unchanged original scope remains **167 registered passes plus nine process checks, one registered failure/one failed file, one skip, three TODOs and one skipped file**. The only failure is the legacy `process.test.js:321` expectation that ICU binding must throw. The actual native ICU API is implemented and verified; removing it or branching on this filename would hide the conflict. [#872](https://github.com/home-lang/home/issues/872) retains that incompatibility. The scope is not declared fully green.

All **fourteen native groups** pass. Changed generation/ownership/ABI checks pass **14 tests / 718 assertions**, peak **409 MB** under **3,840 MB**. Final Debug build passes **38/38**, peak **5,653 MB** under **8,192 MB**; original conformance peaks at **210 MB** under **3,840 MB**. Pickier, Zig formatting and whitespace checks pass. No original assertions, fixtures or deadlines changed.

Source: [f8068cbf0](https://github.com/home-lang/home/commit/f8068cbf090424824bfff95eaa2cfc8d33cc95b6). [211 retained archives, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-process-bindings-os/manifest.json); all fourteen final reports restore their recorded outcomes, including the one known failure. Compile diagnostics and the stale producer zero-failure assertion are retained without passing credit. Remaining binding/OS/native/API work, the ICU expectation conflict, complete Bun-suite and Release/ASAN/all-platform parity remain open under [#66](https://github.com/home-lang/home/issues/66).

### Histogram option validation and exact BigInt transport (2026-10-10)

Histogram construction now validates the options object, finite safe-integer numeric bounds, signed-int64 BigInt bounds and integral precision figures. The minimum highest comparison uses BigInt arithmetic, and BigInt constructor arguments retain their full precision into the native implementation. Native conversion handles both immediate and heap BigInts. Option getters run once. Existing pinned exact extrema and BigInt percentile-map behavior are retained.

Four unchanged upstream performance files pass **60 registered tests, zero failures, skips or TODOs**. All fourteen native regression groups pass, including extended histogram boundaries and exact transport, with nine ABI/ownership tests and 680 assertions. The final Debug build passes 38/38 steps with a 5643 MB peak tree footprint. Pickier and source-hash checks pass.

Source: [8b7cad010](https://github.com/home-lang/home/commit/8b7cad010b05864f7feb1bc709567c1e39bcd7c4). [Retained journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-histogram-options/manifest.json). The local Node control confirms validation and int64 acceptance; its HDR bucket extrema differ from the pinned implementation's exact extrema, and the exploratory control limitation is retained. [#869](https://github.com/home-lang/home/issues/869) remains open for measured utilization/startup counters and full resource/observer semantics. The previous broad process failure [#872](https://github.com/home-lang/home/issues/872), complete Bun-suite parity and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Histogram record bounds and native conversion (2026-10-10)

Histogram recording validates finite integer Numbers within the safe range and positive signed-int64 BigInts before conversion. Rejected values leave count/exceeds unchanged; valid samples above the configured histogram range still increment exceeds. The public constructor also handles immediate and heap BigInts through the JSValue conversion API.

Four unchanged original performance files pass **60 tests, zero failures/skips/TODOs**. All fourteen native regression groups pass, including new recording and constructor checks; nine ABI/ownership tests pass with 680 assertions. The corrected Debug build passes 38/38 steps with a 5658 MB peak tree footprint. Pickier and final source hashes pass. The initial link failure from the unavailable int64 validator template remains in the evidence; the final implementation uses explicit checks before casting.

Source: [dddd41ce9](https://github.com/home-lang/home/commit/dddd41ce92adb6519b602ecf92d0ebe575addf57). [Retained original journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-histogram-record/manifest.json). Direct constructor validation, wider histogram semantics, measured utilization/startup counters and resource/observer behavior remain open in [#869](https://github.com/home-lang/home/issues/869). The earlier [ICU contradiction #872](https://github.com/home-lang/home/issues/872), full Bun-suite parity and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### POSIX polling and socket loop lifecycle ownership (2026-10-10)

Home now compiles the pinned `epoll_kqueue.c` and `loop.c` implementations and excludes their external objects. Both implementations and the two shared loop/poll ABI headers match the Bun pin. Compiler flags and selected native header roots are retained, with explicit C language selection, byte-identical ABI checks and cache inputs. The formerly stale mirrors now include the pinned connect-error and half-open polling changes. POSIX polling is selected only on POSIX targets.

The final Darwin arm64 executable passes five unchanged timer/performance files: **80 tests, zero failures/skips/TODOs**. All fifteen native regression groups pass, including ordinary FIN, independent half-open writes and closure. Nine ABI/ownership tests pass with 680 assertions, four Zig build-support tests pass and the final Debug build passes 42/42 steps with a 5655 MB peak tree footprint. Pickier and tested source hashes pass. A disk-admission refusal and terminal cache cleanup are retained; no refused run receives passing credit.

Source: [accadac96](https://github.com/home-lang/home/commit/accadac96f302a8081694f74ad893cccea92f214) following [ownership da012d086](https://github.com/home-lang/home/commit/da012d086). [Retained logs, original journals and SHA256 evidence](./bun-port-evidence/2026-10-10-poll-ownership/manifest.json). This prepares the kernel-wait boundary; it does not establish measured utilization/startup counters, which remain open in [#869](https://github.com/home-lang/home/issues/869). Windows/libuv ownership, Linux behavioral execution, wider native/API ownership, the prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Measured POSIX event-loop utilization and snapshot deltas (2026-10-10)

Home's owned POSIX polling implementation measures monotonic time immediately around the kernel wait. Per-loop thread-local state starts at the first loop iteration, keeps callbacks in active time and is released at loop teardown. The native performance factory uses the validated boundary after the contiguous pinned dispatcher, preserving existing call IDs and linked class layouts. `eventLoopUtilization()` returns measured cumulative idle/active milliseconds and implements one- and two-snapshot differences.

The final Darwin arm64 executable passes five unchanged timer/performance files: **80 tests, zero failures/skips/TODOs**, plus all fifteen native regression groups. Added controls distinguish timed idle waits from busy JavaScript, verify snapshot subtraction and worker-local measurement, and agree with the local Node control. Ten ABI/ownership tests pass with 684 assertions; the final Debug build passes 42/42 steps with a 5654 MB peak tree footprint. Source hashes match, and Pickier has no errors with one quote-style warning. All scopes were rerun after the final executable hash changed. Initial instrumentation/namespace compile failures remain visible.

Source: [a63446494](https://github.com/home-lang/home/commit/a63446494272c57e558c192499c63c42a56b355a). [Retained logs, journals and SHA256 evidence](./bun-port-evidence/2026-10-10-loop-utilization/manifest.json). Windows libuv measurement is explicitly unimplemented instead of fabricating counters; Linux execution remains unverified. Startup milestones, resource/observer semantics and broader performance behavior remain open in [#869](https://github.com/home-lang/home/issues/869). The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Measured startup milestones and live node timing (2026-10-10)

VM lifecycle hooks now record actual engine creation, environment setup, bootstrap completion, first loop entry and exit in milliseconds relative to performance origin. The compatibility field `v8Start` reports Home's JSC initialization boundary; `nodeStart` and `startTime` use the actual VM performance origin. Live getters expose these milestones and measured idle time. Natural and explicit process exit record the exit timestamp before callbacks. `PerformanceNodeTiming` now extends `PerformanceEntry` directly, preserving its getters and serialization method instead of discarding them through `$toClass`.

The final Darwin arm64 executable passes five unchanged timer/performance files: **80 tests, zero failures/skips/TODOs**, and all fifteen native regression groups. Added checks validate timing order, live idle values, inheritance, illegal construction, JSON serialization and natural/explicit exit. Ten ABI/ownership tests pass with 684 assertions; the final Debug build passes 42/42 steps with a 5647 MB peak tree footprint. Source hashes match and Pickier has no errors with one quote-style warning. The initial prototype/brand failure and three disk-admission refusals remain in the evidence. Final scopes were rerun after terminal cleanup of obsolete task executables, with guards unchanged.

Source: [5a45ba39b](https://github.com/home-lang/home/commit/5a45ba39bbe995cd6bd05f56b3ac76b561ac84fb). [Retained original journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-startup-timing/manifest.json). Wider standalone/Bake/worker milestone behavior, Windows libuv idle measurements, Linux execution and full resource/observer semantics remain open in [#869](https://github.com/home-lang/home/issues/869). The earlier [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Performance observer queue and subscription lifecycle (2026-10-10)

Mixed native and Node entry types now share one delivery queue. `takeRecords()` drains pending native records, Node records and queued callback entries in chronological order. Callback receiver and owner identity match the observer. Subscription arguments and mode transitions validate before Node registry mutation; empty/unsupported multiple subscriptions disconnect and reset mode. Disconnect clears queued data and invalidates stale deliveries across re-observation.

Nine unchanged upstream timer/performance/net/HTTP observer files pass **81 registered tests plus three process checks, zero failures/skips/TODOs**. All sixteen native regression groups pass. The extended ordinary net/mark regression additionally verifies same-turn coalescing to one callback in both Node and Home; its final test-only additions were rerun on the same executable. Ten ABI/ownership tests pass with 684 assertions and the Debug build passes 42/42 steps with a 5667 MB peak tree footprint. Source hashes match; Pickier has no errors and four existing style warnings.

Source: [8b4b1cced](https://github.com/home-lang/home/commit/8b4b1cced1b5e4aaa08b3e16b4121f3f0bebf65b). [Retained original journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-performance-observer/manifest.json). Full resource timing construction/buffering, supported-type breadth, entry-list branding and remaining option/error semantics remain open in [#869](https://github.com/home-lang/home/issues/869). Windows measurement, Linux execution, wider startup paths, the previous [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Branded performance observer entry lists (2026-10-10)

Node observer callbacks now return actual exported `PerformanceObserverEntryList` instances backed by privately owned chronological buffers. Public construction and invalid receivers use native error codes. Method signatures, missing arguments, string coercion and nullish optional type filtering follow the Node control. Returned arrays are independent copies while entry identities are preserved, and the prototype exposes the standard string tag.

Nine unchanged upstream timer/performance/net/HTTP observer files pass **81 tests plus three process checks, zero failures/skips/TODOs**; all sixteen native regression groups pass. Added controls check branding, construction/receiver errors, signatures, filtering and copies across native and Node entries. Ten ABI/ownership tests pass with 684 assertions and the final Debug build passes 42/42 steps with a 5644 MB peak tree footprint. Source hashes match; Pickier has no errors and four existing style warnings. The initial mistaken Node signature assertion and two disk-admission refusals remain visible. Terminal cache cleanup preserves newest outputs and invalidates stale task manifests before the final rebuild.

Source: [affc7caaa](https://github.com/home-lang/home/commit/affc7caaa3fea15376409209bbdda7c827cacbfc). [Retained journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-performance-entry-list/manifest.json). Full resource construction/buffering, supported-type breadth, inspection/global-constructor interactions and remaining performance semantics remain open in [#869](https://github.com/home-lang/home/issues/869). Windows measurement, Linux execution, wider startup paths, the prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Node resource entries and buffer lifecycle (2026-10-10)

Home's owned Node builtin now creates resource timing entries with live timing references, body/cache/status/delivery metadata and JSON getters. Node timeline queries, clearing, buffered resource observation, overflow recovery and event listener/property forwarding use the shared observer registry. ResourceTiming, PerformanceResourceTiming and NetworkLoadMetrics also compile from Home; their external objects are excluded, eight selected implementation/header files match the pin, and ABI/header cache checks run before compilation.

Nine unchanged timer/performance/net/HTTP observer files pass **81 tests plus three process checks, zero failures/skips/TODOs**; all seventeen native regression groups pass. The ordinary Node control verifies fields, identity, live timing, queries, copies, buffered observation, overflow recovery and both listener/property handlers. Ten ABI checks pass with 684 assertions, four Zig build-support tests pass, and the Debug build passes 48/48 steps with a 5657 MB peak tree footprint. Source hashes match; Pickier has no errors and four existing style warnings.

Source: [456552ef6](https://github.com/home-lang/home/commit/456552ef6f35471e956bbe1f7c520622c2dd8250). [Retained original journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-resource-timing/manifest.json). [Global/fetch resource integration](https://github.com/home-lang/home/issues/873) remains open: the global WebCore creation stub, native overflow processing and automatic fetch producers do not yet share the Node resource timeline. Further argument/coercion, selective clearing and native base-class interactions remain open under [#869](https://github.com/home-lang/home/issues/869). Windows/Linux/wider startup coverage, the prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Shared global/Node resource timeline and full global-object ownership (2026-10-10)

Global creation, queries, clearing/resizing and constructors now use the owned resource timeline and observer registry. Entry identities are stable across global/Node APIs, including buffered observation and selective clearing. Home now compiles the full pinned `ZigGlobalObject.cpp` implementation and excludes its external object, alongside the separate reduced-realm helper. The global header matches the pin and selected native ABI. `JSPerformance.cpp` is also compiled from Home. Module-backed constructors initialize during VM bootstrap and test-realm creation before user code linking.

The final seven-file unchanged scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs**. The failure is the legacy zero-argument resource no-op assertion [#874](https://github.com/home-lang/home/issues/874), so this scope is not green. All eighteen ordinary native regression groups, ten ABI tests/684 assertions and four Zig build-support tests pass. The final Debug build passes 52/52 steps with a 5652 MB peak tree footprint. Weak sweeps now return only a boolean and timer sampling uses a noinline frame; the unchanged collection assertion passes after an enabled histogram remained conservatively rooted.

Source: [cc2d9c356](https://github.com/home-lang/home/commit/cc2d9c3566ae81b9f05eac1211266845f280fb9d). [Retained logs, journals and SHA256 evidence](./bun-port-evidence/2026-10-10-global-resource/manifest.json). A prior Deno performance file trapped in global-name resolution; bootstrap initialization is corrected statically, with the captured diagnostics retained and that file unverified. The web performance file's historical constructor-crash regression is excluded from later execution; its metadata fix receives static verification only. No original assertion or fixture is edited. Initial compile/stale-binary/constructor/weak-lifetime failures and disk refusal remain visible.

Automatic fetch producers and remaining base-class/option/platform semantics remain open in [#873](https://github.com/home-lang/home/issues/873) and [#869](https://github.com/home-lang/home/issues/869). The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66). Future cache pruning must retain both active outputs for the reduced helper and full global implementation, which share the selected compile-database basename.

### Automatic measured HTTP fetch resource timing (2026-10-10)

HTTP-thread callbacks now carry monotonic request preparation, first incoming response header data, transport completion and encoded payload counts. Fetch tasklets accumulate decoded delivered bytes under their mutex, convert timestamps relative to the VM performance origin, root temporary JS values and publish exactly once on successful completion. Automatic HTTP/1 entries share global/Node timeline and observer identity. Node HTTP adapters are kept distinct from fetch producers.

Valid local plain, streamed, gzip and canceled-body controls pass. All nineteen ordinary native regression groups, ten ABI tests/684 assertions and four Zig build-support tests pass. The final Debug build passes 52/52 steps with a 5656 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874); that scope is not green. Final source hashes match. Initial compile diagnostics, disk refusals and terminal cache cleanup remain visible; both global-object producers are preserved.

Source: [42ef6e765](https://github.com/home-lang/home/commit/42ef6e765fdbeb9cd409f13c6b5c1a44b96b5721). [Retained journals, logs and SHA256 evidence](./bun-port-evidence/2026-10-10-fetch-resource/manifest.json). HTTP/2/3, DNS/TLS/connection phases, full redirect/informational timelines, failed requests, data/file fetches and partial-consumption accounting remain open in [#873](https://github.com/home-lang/home/issues/873)/[#869](https://github.com/home-lang/home/issues/869). Unavailable milestones are left unset. The previously excluded constructor/Deno regression files remain unverified and were not rerun. The earlier [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Fetch informational/redirect phases and request cork lifetime (2026-10-10)

HTTP/1 snapshots now distinguish first informational response timing from final headers, retain the redirect-chain interval and record the final-hop fetch start. Tasklets expose these measured fields while keeping one entry for the original fetch URL. Valid server early hints initially disappeared on reused connections: the Node request adapter corked the same stream once per request without uncorking. It now balances that internal cork on the next tick, preserving connection reuse and informational delivery. The ineffective ended-bit attempt is removed.

The ordinary early-hints and two-hop redirect control passes with ordering, body sizes and one-entry identity. All nineteen native groups, ten ABI tests/684 assertions and four Zig build-support tests pass; the final Debug build passes 52/52 steps with a 5645 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Source hashes match; Pickier has no errors and one existing quote-style warning after adjacent lint cleanup. Initial failed controls, diagnostics, disk refusal and terminal cache cleanup remain visible.

Source: [4652005a4](https://github.com/home-lang/home/commit/4652005a4b0f81ff2e7548518cd593b69cc630ed). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fetch-response-phases/manifest.json). Complete cross-origin/redirect/protocol exposure, DNS/TLS/connection phases, HTTP/2/3, failure/data/file cases and partial-consumption accounting remain open in [#873](https://github.com/home-lang/home/issues/873)/[#869](https://github.com/home-lang/home/issues/869). The excluded constructor/Deno regression files remain unverified and were not rerun. The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Measured fresh TCP/TLS fetch connection phases (2026-10-10)

Fresh direct connection creation/open and TLS handshake callbacks now publish connect-start/end and secure-connection-start timestamps through HTTP-thread snapshots into the shared resource timeline. Pooled requests leave new connection/handshake fields unset. Proxy and unix-socket paths are not labeled as origin connection measurements.

Ordinary fresh/pooled TCP and local trusted TLS controls pass with phase ordering. All twenty native groups, ten ABI tests/684 assertions and four Zig build-support tests pass; the Debug build passes 52/52 steps with a 5657 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Source hashes match and Pickier passes. Initial controls used the wrong trust anchor and an unnormalized lookup URL; those failures remain visible, and final TLS verification uses the existing issuing CA without bypassing verification.

Source: [7f0eb8a88](https://github.com/home-lang/home/commit/7f0eb8a885c5778ebe90ba0eb6533ed0fc4cf7d4). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fetch-connection-phases/manifest.json). DNS, proxy/unix phases, protocol/ALPN exposure, HTTP/2/3, complete redirect/cross-origin exposure, failure/data/file cases and partial-consumption accounting remain open in [#873](https://github.com/home-lang/home/issues/873)/[#869](https://github.com/home-lang/home/issues/869). Excluded constructor/Deno regression files remain unverified and were not rerun. The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Fetch DNS lookup and negotiated protocol snapshots (2026-10-10)

Internal resolver requests now record monotonic lookup timestamps. The owned connector notifies typed HTTP owners on their loop at the resolve boundary, separating DNS from TCP open and withholding completed historical cache timestamps from new request timing. Negotiated ALPN bytes come directly from the TLS API and are copied into callback snapshots. Usockets `context.c` compiles from the pin with the DNS hook; qualified compile-source selection avoids unrelated vendor files with the same basename.

The ordinary local hostname lookup and trusted generic TLS-listener ALPN controls pass. All twenty native groups, ten ABI tests/684 assertions and five Zig build-support tests pass; the Debug build passes 54/54 steps with a 5668 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Source hashes match and Pickier passes. Initial no-ALPN failure and disk refusal remain visible; terminal cache cleanup preserves both global-object and context producer outputs.

Source: [2dd946c6a](https://github.com/home-lang/home/commit/2dd946c6a87b00d7b8dc45e5aa259b1277c1b3d9). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fetch-dns-protocol/manifest.json). [HTTPS server ALPN forwarding](https://github.com/home-lang/home/issues/875) is a separate gap: the adapter drops the option and the resource getter correctly remains unset when negotiation is absent. DNS cache/coalescing/cross-thread edges, synchronous cached lookup, proxy/unix and other protocol paths remain open in [#873](https://github.com/home-lang/home/issues/873)/[#869](https://github.com/home-lang/home/issues/869). Excluded constructor/Deno regression files remain unverified and were not rerun. The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### HTTPS static-list ALPN forwarding and selection (2026-10-10)

HTTPS adapters now forward `ALPNProtocols` and normalize array/encoded-buffer forms through the existing TLS helper. The HTTP server installs a static ALPN selector on its SSL_CTX using server-owned protocol config. Valid preference, encoded-buffer and reused-connection controls negotiate actual HTTP/1.1 and expose it in resource timing without disabling certificate verification.

All twenty ordinary native groups, ten ABI tests/684 assertions and five Zig build-support tests pass; the corrected Debug build passes 54/54 steps with a 5652 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Source hashes match; Pickier has no errors and one existing quote-style warning. The initial native namespace compile failure remains visible.

Source: [264bf4d93](https://github.com/home-lang/home/commit/264bf4d933e5040d2e5a2f5b628e37d1d25e86be) with [forwarding d21ce2d58](https://github.com/home-lang/home/commit/d21ce2d58a0668730b8cdaeea8cdffd015dfba62). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-https-alpn/manifest.json). [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532) remain open for dynamic callbacks, SNI context handoff, reload/reconfiguration, encoding/length edges and wider lifecycle/platform behavior. The excluded constructor/Deno regression files remain unverified and were not rerun. The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Binary-safe ALPN config and static SNI selector handoff (2026-10-10)

Internal TLS config now owns ALPN as an explicit-length slice. Clone, deinit, transfer, content equality/hash and socket consumers preserve all protocol bytes. HTTP ALPN selectors reference per-context server config; registered SNI contexts receive their own selector through an accessor over app-owned contexts.

Valid embedded-zero protocol IDs, caller-buffer mutation, preference order, distinct context contents and trusted SNI controls pass. All twenty-one native groups, ten ABI tests/684 assertions and five Zig build-support tests pass; the corrected Debug build passes 54/54 steps with a 5645 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Source hashes match and Pickier passes. The initial string-conversion compile diagnostic remains visible.

Source: [c3dd1b308](https://github.com/home-lang/home/commit/c3dd1b3082ca804d6fee2d2f281f19e50e097a9f). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-https-alpn-storage/manifest.json). [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532) remain open for dynamic callbacks/SNI handoff, reload/reconfiguration, malformed-list validation and wider lifetime/platform behavior. Excluded constructor/Deno regression files remain unverified and were not rerun. The prior [ICU contradiction #872](https://github.com/home-lang/home/issues/872), remaining native/API ownership, full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### HTTPS ALPN callback arguments and selection (2026-10-10)

HTTPS adapters now retain a protected callback and bridge SNI plus offered protocols into protocol selection. Native selectors use offered bytes for the negotiated result, protect the server during the call and preserve TLS routing state. Default and registered SNI contexts receive the selector. Valid trusted repeated handshakes and HTTP requests pass; the valid argument/selection subset also passes the Node reference control.

All twenty-two ordinary native groups, ten ABI tests/684 assertions and five Zig build-support tests pass; the final Debug build passes 54/54 steps with a 5647 MB peak tree footprint. The unchanged seven-file scope retains **60 passes plus three process checks, one registered failure/one failed file, no skips/TODOs** under [#874](https://github.com/home-lang/home/issues/874), so it is not green. Final source hashes match. Pickier has no errors and one existing quote-style warning. Initial host-memory stop, disk refusal, terminal cache cleanup and portability/validation/receiver control failures remain visible.

Source: [1f8514300](https://github.com/home-lang/home/commit/1f8514300a2cb1720d52d26c16dd58279e54a654). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-https-alpn-callback/manifest.json). **Accepted-TLSSocket receiver compatibility is incomplete:** the user callback currently receives undefined as its receiver. The incorrect server-receiver test expectation was removed after checking Node; receiver parity is not claimed. Exact constructor validation timing, errors/shutdown/reentrancy, reload/reconfiguration, encoding and platform coverage remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regression files remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### ALPN wire selection and corpus name-filter forwarding (2026-10-10)

HTTPS and `tls.Server` callbacks now decode protocol names as ASCII and return a length-prefix offset to native selection. Selection preserves the original offered bytes and first-match behavior when distinct identifiers share an ASCII name. Negotiated protocol getters use Latin-1. HTTPS constructor callback acceptance now matches Node's deferred validation phase; callback/list conflicts still reject immediately. The complete ordinary trusted ALPN control passes on both Node and Home.

Corpus dispatch was discarding name filters before invoking the native runner. It now forwards every supported alias through file, multiple-file, directory and subset routes. Ordinary integration controls verify excluded bodies do not execute; missing/invalid/no-match patterns fail. Final verification passes **22 native groups, ten ABI tests/684 assertions and five Zig build-support tests**. The final Debug build passes **54/54 steps**, peaking at 5654 MB. The unchanged seven-file baseline retains **60 passes plus three process checks and one registered failure/failed file (#874), no skips/TODOs**. All eight selected original files match pinned source bytes.

The additional TLS selection is **not credited as validated coverage**. The initial attempt ran all 38 cases because the filter was lost. After forwarding, the command executes one passing case and filters 37; JUnit represents those cases as skips while process counters report zero intentional skips. The strict validator rejects that discrepancy. [#876](https://github.com/home-lang/home/issues/876) tracks filtered-case accounting and remaining corpus CLI options. Initial ordinary fixture failures, disk refusal, terminal cleanup and existing style/format findings are retained.

Sources: [ALPN 9ec6ebcd6](https://github.com/home-lang/home/commit/9ec6ebcd61c4bfd9a6b7757390f74d7f229559b3), [corpus filters efde19005](https://github.com/home-lang/home/commit/efde190055eb3660c2021459c4745a0445b07bd4). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-alpn-wire-corpus-filters/manifest.json). HTTPS accepted-TLSSocket receiver, callback errors/lifecycle and reload remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Native case provenance and corpus retry/repeat/timeout options (2026-10-10)

The native reporter now emits a separate internal case artifact with entry ordinal, identity, result and role. Its path is bound to the requested JUnit output, preserving parent evidence when tests launch nested reporters. Corpus journals retain its hash; validation requires exact correspondence with public JUnit and terminal process counters. Filtered cases, intentional skips, TODOs and failed retry attempts stay distinct and receive no passing-case credit. Public JUnit retains the pinned format, including separate retry entries and anonymous skips.

Corpus dispatch now forwards retry, rerun-each and timeout values. Explicit timeout values take precedence over the CI launch default. Ordinary controls verify repeated body execution, retry success, terminal retry failure, mixed outcome classification and a pending-promise deadline. The unchanged original valid TLS callback selection and retry-reporter case both pass strict evidence validation. All nine selected original files match pinned source bytes.

Final verification passes **23 native groups and 28 validator controls**; 32 retained owned report controls reproduce their expected positive/negative outcomes. The Debug build passes **54/54 steps**, peaking at 5652 MB. Across the nine original files, the result is **62 passes plus three process checks, one registered failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. This is selected coverage and retains a failure. Initial fixture/compile diagnostics, profile-timeout override, disk stop and terminal cleanup are retained. Intermediate public-XML changes were discarded before publication to preserve the pinned contract.

Source: [ce78f49fd](https://github.com/home-lang/home/commit/ce78f49fd6b104555e9d047a96a427eaef745302). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-corpus-case-provenance/manifest.json). Suite-wide options and broader configuration/execution semantics remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS callback receiver and lifecycle compatibility remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Coordinated native corpus suite execution (2026-10-10)

Suite-wide shard/bail/randomization/concurrency/coverage options now route common-root registered corpus suites through one native invocation. The native runner owns selection, ordering, shared realm, concurrency and coverage behavior. Native option parsing distinguishes file positionals from option values before corpus path rewriting. Ordinary shard partitions and seeded order match direct native execution; global bail stops later bodies, concurrent tests share the expected realm across files, and coverage includes the exercised helper.

A suite journal records one invocation and a hashed source inventory separately from observed cases. Source hashes are checked after execution. Native terminal counters support bail exits without a normal console summary. Validation requires exact case metadata/JUnit correspondence and rejects unknown case sources or inconsistent inventory digests. Unexecuted inventory entries receive no passing credit. Public JUnit retains the pinned format.

Final verification passes **24 native groups and 31 validator controls**, with 30 retained control reports reproducing their expected positive/negative outcomes. The final Debug build passes **54/54 steps**, peaking at 5666 MB. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original source assertions and snapshots are unchanged. Initial validator/compiler diagnostics remain visible.

Source: [05bff8757](https://github.com/home-lang/home/commit/05bff8757acfeec11c894a95c97340103236b1d9). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-native-corpus-suite/manifest.json). Mixed roots/targets, prepared subset/vendor integration, script-mode, parallel/isolate/changed options, reporter overrides and broader configuration/cwd/platform semantics remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver and lifecycle compatibility remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Isolation and parallel corpus case provenance (2026-10-10)

Isolation/parallel options now use coordinated corpus execution. Worker IPC pairs case metadata with JUnit fragments, carries retry-attempt deltas and preserves aggregate order. The merger reindexes ordinals to the merged JUnit sequence and writes coordinator terminal counters. Missing or incomplete worker evidence remains unvalidated. Empty workers no longer announce nonexistent JUnit paths. Capture options are inserted after `test`, preserving trailing user option/value pairs. Public JUnit remains unchanged.

Ordinary controls verify fresh realms, mixed parallel retry/filter/skip/TODO outcomes, parallel coverage and empty modules without invented case credit. Final verification passes **24 native groups and 31 validator controls**; 40 retained control reports reproduce their expected outcomes. The recovered Debug build passes **54/54 steps**, peaking at 5679 MB. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. Initial option-placement/empty-worker failures, disk stops/refusals and derived-cache cleanup remain visible; guard limits were preserved.

Source: [424f1c6ae](https://github.com/home-lang/home/commit/424f1c6aebc38a20aba0e056f0fabc1c7867dced). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-parallel-corpus-provenance/manifest.json). Worker crash/signal/respawn/early-bail paths, changed/reporter options, mixed roots, prepared plan/vendor/script-mode integration and broader config/cwd/platform verification remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver/lifecycle remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Corpus reporter configuration and changed-file selection (2026-10-10)

Corpus capture now uses an internal report output option instead of replacing the public reporter/outfile flags. The native case collector writes internal evidence and requested public JUnit output, preserving dots/console configuration; parallel aggregation follows both destinations. Native terminal metadata remains available for zero-case runs. Ordinary public dots/JUnit and parallel public JUnit controls validate alongside internal artifacts.

Changed-file selection now uses coordinated native execution. An ordinary Git fixture verifies that a tracked dependency change selects the affected test, matching direct native execution. A clean Git state executes no bodies and receives zero passing-case credit.

Final verification passes **24 native groups and 31 validator controls**, with 50 retained control reports reproducing their expected outcomes. The corrected Debug build passes **54/54 steps**, peaking at 5662 MB. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. Configuration/compile diagnostics and disk-admission cleanup remain visible; guards were preserved.

Source: [5088d7472](https://github.com/home-lang/home/commit/5088d7472adffbbe9231ad6c307c5c5d586f8f26). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-corpus-reporters-changed/manifest.json). Broader reporter/empty-output/config combinations, watch/Git edge cases, mixed roots, prepared plan/vendor/script-mode integration, worker lifecycle and all-platform verification remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver/lifecycle remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Explicit corpus configuration and working directories (2026-10-10)

Explicit `--config`/`-c` and `--cwd` now preserve caller context during coordinated corpus execution. Relative configuration and preload paths resolve through native CLI behavior; case metadata resolves against the recorded effective working directory. Short optional flags retain attached values. Source inventory paths preserve their sentinel allocation ownership. A clean changed-selection run retains internal terminal evidence without creating an empty public JUnit document.

Final verification passes **24 native groups and 32 validator controls**; 60 retained control reports reproduce their expected outcomes, including failure and incomplete-journal controls. The corrected Debug build passes **54/54 steps**, peaking at 5670 MB. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. Initial configuration, disk-admission, fixture-hash and short-config failures remain visible.

Source: [f82d339db](https://github.com/home-lang/home/commit/f82d339dba8af71d89462a4ad77017b61411d3a4). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-corpus-context/manifest.json). Broader config/preload provenance and combinations, mixed roots, prepared plan/vendor/script-mode integration, watch/Git edge cases, worker lifecycle and all-platform verification remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver/lifecycle remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Corpus target bases and root aliases (2026-10-10)

Coordinated suite inventories now resolve relative targets from the effective native cwd. Canonical cwd and root paths identify the actual sources across symlink and dot aliases. Absolute and relative spellings of the same root can be used together; overlapping directory/file selections retain native deduplication and one inventory entry per canonical source. Direct native controls verify all four routes. Native execution still owns the requested symlink spelling returned by `process.cwd()`.

Verification covers **24 native groups**: 23 passed in the initial batch; the changed suite passed after correcting a symlink-cwd fixture expectation, with 26 retained suite reports. **32 validator controls and 54/54 Debug steps** pass; build peak tree footprint is 5917 MB. All 88 retained control reports reproduce expected outcomes, including failures and incomplete journals. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. Root Pickier refused its generated file count; targeted Pickier passes. Preliminary failures and terminal-only derived-cache cleanup remain visible.

Source: [01b1d7fa8](https://github.com/home-lang/home/commit/01b1d7fa88026109a54588f3d716f88d74d7bb87). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-corpus-targets/manifest.json). Distinct roots/mixed targets, broader config/preload provenance, prepared plan/vendor/script-mode integration, worker lifecycle, watch/Git edges and all-platform verification remain open in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver/lifecycle remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Pending observer entries and supported-type identity (2026-10-10)

Replacing mixed mark/resource observation with a resource-only subscription now drains pending native entries before disconnecting native observation. Existing records remain available through `takeRecords()` or the coalesced callback, while subsequent excluded marks stay excluded. `supportedEntryTypes` now returns one frozen sorted array with stable identity. Expanded controls cover queue draining, callback delivery, disconnect and repeated buffered-resource observation, and pass under Node and the built Home runtime. Behavior follows the [Node observer reference](https://github.com/nodejs/node/blob/v25.2.1/lib/internal/perf/observe.js).

Final verification passes **24 native groups, 32 validator controls and 54/54 Debug steps**; build peak tree footprint is 5660 MB. All 42 retained control reports reproduce their expected outcomes. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. The pre-fix identity failure and disk-admission refusals remain visible. Obsolete download/tool caches and terminal build duplicates were reclaimed without changing guard thresholds. Pickier reports zero errors and one existing quote-style warning.

Source: [83bf169b7](https://github.com/home-lang/home/commit/83bf169b7abbb55baffa5fc63ec3b2b017babdd3). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-observer-options/manifest.json). Wider observer options/coercion/inspection, native base-class behavior, missing producers and platform/performance corpus verification remain open in [#869](https://github.com/home-lang/home/issues/869)/[#873](https://github.com/home-lang/home/issues/873). Corpus integration gaps remain in [#876](https://github.com/home-lang/home/issues/876). HTTPS receiver/lifecycle remain open in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Node performance entry class semantics (2026-10-10)

Net and HTTP performance producers now construct privately branded `PerformanceNodeEntry` objects inheriting from the global `PerformanceEntry`. The existing measured start/duration and merged producer details remain intact. Validated read-only getters, fresh JSON objects retaining detail identity, class identity and the Node-compatible Object tag pass ordinary TCP/HTTP controls under Node and built Home. Behavior follows the [Node entry reference](https://github.com/nodejs/node/blob/v25.2.1/lib/internal/perf/performance_entry.js).

Final verification passes **24 native groups, 32 validator controls and 54/54 Debug steps**; final build peak tree footprint is 5900 MB. All 42 retained control reports reproduce expected outcomes. The nine original selected files retain **62 passes plus three process checks, one failure/failed file (#874), 40 filtered cases and zero skips/TODOs**. Original assertions and snapshots are unchanged. Initial identity/tag-control failures, the preliminary build, corrected-build disk refusal and terminal cache cleanup remain visible. Pickier reports zero errors and three existing warnings.

Source: [e50b4c942](https://github.com/home-lang/home/commit/e50b4c94259a3475b44c8757bf5318324e9fba28). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-node-performance-entry/manifest.json). Borrowed native base methods, constructor interactions, inspection, missing producers and full performance/platform verification remain open in [#869](https://github.com/home-lang/home/issues/869)/[#873](https://github.com/home-lang/home/issues/873). Corpus integration remains in [#876](https://github.com/home-lang/home/issues/876); HTTPS receiver/lifecycle remain in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Deprecated constructors and exact JUnit names (2026-10-10)

`util.deprecate` now converts its built-in wrapper through the native constructor helper before preserving the original prototype and arity. Ordinary constructor/subclass/receiver controls pass under Node and Home; unchanged upstream warning and code-validation process checks pass. Behavior follows the [Node deprecation reference](https://github.com/nodejs/node/blob/v25.2.1/lib/internal/util.js). JUnit control-character escaping now flushes preceding text and advances its source position, preserving newline/tab/carriage-return case names and metadata identities.

The expanded final scope validates **599 passes, one upstream skip, three TODOs, 40 filtered cases and two process checks across 18 original files**. This includes 16 utility/events/URL/MIME/path/assert files and selected ordinary TLS/reporter cases. All **24 native groups, 32 validator controls and 54/54 Debug steps** pass; corrected build peak tree footprint is 5885 MB. All 94 retained report outcomes reproduce expected results. Source hashes match the pin. Original assertions and snapshots are unchanged. Initial constructor integration failures, metadata mismatch, rejected glob inference, disk refusals and terminal duplicate cleanup remain visible. Pickier reports zero errors and one existing warning.

Source: [b68665aa4](https://github.com/home-lang/home/commit/b68665aa4e9387a6bc95c1ccc9406e44fb61a60a). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-utility-survey/manifest.json). The earlier performance scope retains [#874](https://github.com/home-lang/home/issues/874) and was not rerun in this utility batch. Historical invalid-URL metadata remains unvalidated and excluded from final credit. XML-invalid control-code policy, broader constructor/platform behavior and corpus integration remain open in [#876](https://github.com/home-lang/home/issues/876). Performance/base-class gaps remain in [#869](https://github.com/home-lang/home/issues/869)/[#873](https://github.com/home-lang/home/issues/873); HTTPS receiver/lifecycle remain in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Event thenable capture and async emission results (2026-10-10)

Rejection capture now accepts ordinary thenables, reads `then` once, preserves its receiver and routes access/call errors into error emission. Capture suppression is respected and its prior state restored. `EventEmitterAsyncResource.emit()` returns the actual listener-presence boolean while retaining creation-time async-local context and listener receiver. Node comparison controls and the unchanged full rejection-capture chain pass, following the [Node events reference](https://github.com/nodejs/node/blob/v25.2.1/lib/events.js).

Final verification passes **24 native groups, 32 validator controls and 54/54 Debug steps**; build peak tree footprint is 5903 MB. Eleven original files validate **69 passes plus eight process checks, zero failures/skips/TODOs and 40 filtered cases**. All 54 retained report outcomes reproduce expected results. Original assertions/snapshots and pinned source hashes are unchanged. The pre-fix failure, disk refusals and terminal duplicate/package-download cleanup remain visible; guard thresholds were preserved. Pickier reports zero errors and one existing warning.

Source: [9382ce990](https://github.com/home-lang/home/commit/9382ce990a66be47fc065233f5d4b2687be65785). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-events-capture/manifest.json). Full async-resource constructor/ID/association/capture combinations, EventTarget/iterator backpressure and broader platform/event corpus semantics remain open under [#66](https://github.com/home-lang/home/issues/66). Earlier [#874](https://github.com/home-lang/home/issues/874)/[#872](https://github.com/home-lang/home/issues/872) remain open and were not rerun. Corpus integration remains in [#876](https://github.com/home-lang/home/issues/876); performance gaps in [#869](https://github.com/home-lang/home/issues/869)/[#873](https://github.com/home-lang/home/issues/873); HTTPS receiver/lifecycle in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open.

### Async event resource association and rejection context (2026-10-10)

`EventEmitterAsyncResource` now supports string names, direct-constructor name validation and subclass naming. Its private referencing resource exposes the associated emitter through a getter; resource and ID accessors are read-only and delegate to the underlying resource. Explicit/default rejection capture no longer overrides emission outside the resource scope. Listener execution and captured errors retain the actual creation-time async-local context, receiver and boolean result. Ordinary Node/Home controls and unchanged original resource tests pass, following the [Node events reference](https://github.com/nodejs/node/blob/v25.2.1/lib/events.js).

Final verification passes **24 native groups, 32 validator controls and 54/54 Debug steps**; build peak tree footprint is 5886 MB. Thirteen original files validate **71 passes plus nine process checks, zero failures/skips/TODOs and 40 filtered cases**. All 56 retained report outcomes reproduce expected results. Original assertions/snapshots and pinned source hashes are unchanged. The pre-fix failure, disk refusals and terminal cleanup remain visible; guards were preserved. Pickier reports zero errors and one existing warning.

Source: [9ca081571](https://github.com/home-lang/home/commit/9ca08157131e3f315cd873da926308f72e32d56d). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-event-resource/manifest.json). **Underlying AsyncResource IDs remain zero and native lifecycle/producer hooks remain incomplete**; delegated getters do not establish real ID behavior. [#877](https://github.com/home-lang/home/issues/877) tracks that boundary, with [#871](https://github.com/home-lang/home/issues/871)/[#856](https://github.com/home-lang/home/issues/856) for related context coverage. Earlier [#874](https://github.com/home-lang/home/issues/874)/[#872](https://github.com/home-lang/home/issues/872) remain open and were not rerun. Corpus integration remains in [#876](https://github.com/home-lang/home/issues/876); performance gaps in [#869](https://github.com/home-lang/home/issues/869)/[#873](https://github.com/home-lang/home/issues/873); HTTPS receiver/lifecycle in [#875](https://github.com/home-lang/home/issues/875)/[#532](https://github.com/home-lang/home/issues/532). Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Explicit resource and nextTick lifecycle hooks (2026-10-10)

Explicit `AsyncResource` construction and nextTick scheduling now share a per-VM ID allocator. Trigger IDs derive from the tracked execution scope or explicit option. Resource scope entry establishes the executing ID/resource, emits before/after around the actual callback and restores execution plus async-local state after exceptions. Construction emits init; explicit destruction schedules destroy. TickObject queue execution emits actual before/after/destroy transitions. Independent hook wrappers preserve enable/disable ownership and dispatch snapshots. Node/Home controls verify IDs, relationships, scope restoration and delivery.

Final verification passes **25 native groups, 32 validator controls and 54/54 Debug steps**; build peak tree footprint is 5886 MB. Fourteen original files validate **75 passes plus nine process checks, zero failures/skips/TODOs and 40 filtered cases**. All 57 retained report outcomes reproduce expected results; original assertions/snapshots and pin hashes are unchanged. The initial repeated-destroy reference expectation and pre-build disk refusal remain visible. Pickier retains seven existing builtin diagnostics and four warnings; the committed baseline reproduces those diagnostics. This is not a clean whole-repository lint claim.

Source: [dbedb5d8d](https://github.com/home-lang/home/commit/dbedb5d8db11ea22a0cba806588d6b17d75937bd). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-async-resource-hooks/manifest.json). **Promise, timer and native IO/worker ID/lifecycle boundaries remain unconnected**; execution APIs are complete only in tracked explicit-resource and TickObject scopes. Collection cleanup registration is implemented but not behaviorally verified here. Full hook teardown/platform behavior remains in [#877](https://github.com/home-lang/home/issues/877), with [#871](https://github.com/home-lang/home/issues/871)/[#856](https://github.com/home-lang/home/issues/856) for related context coverage. Earlier [#874](https://github.com/home-lang/home/issues/874)/[#872](https://github.com/home-lang/home/issues/872) remain open and were not rerun. Corpus #876, performance #869/#873 and HTTPS #875/#532 gaps remain open. Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Native timer resource lifecycle (2026-10-10)

Home now owns the native timer callback bridge through its ABI-matched unity. Timer creation, firing, cancellation and completion deliver actual init/before/after/destroy transitions. Callback scope sets the executing timer ID/resource/trigger inside the restored native async-local context. Intervals retain their ID; refreshing a completed timeout creates a new resource ID. Lifecycle calls stop with script execution. Node/Home controls cover timeouts, immediates, intervals, cancel and completed-timeout refresh. Generated timer source bytes and exactly one owned unity include are verified.

Final runtime verification passes **25 native groups, 32 validator controls and 54/54 Debug steps**; recovered build peak tree footprint is 5908 MB. Fifteen original files validate **95 passes plus nine process checks, zero failures/skips/TODOs and 40 filtered cases**. All 58 retained report outcomes reproduce expected results; original assertions/snapshots and pin hashes are unchanged. ABI verification combines 152 initial passes with four corrected/new passing checks, for **156 controls**; all five Zig build-support tests pass. Initial ownership/deadline/fixture failures remain visible, with unchanged deadlines. Pickier has zero errors and one warning. Interrupted build, admission refusal and derived-cache cleanup remain retained.

Source: [5caf2ac88](https://github.com/home-lang/home/commit/5caf2ac88e413bb3d4eded9fb46d406e85bef5b8). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-timer-hooks/manifest.json). Promise and native IO/worker hook propagation, wider timer refresh/error/teardown/collection behavior and all-platform verification remain open in [#877](https://github.com/home-lang/home/issues/877). Earlier [#874](https://github.com/home-lang/home/issues/874)/[#872](https://github.com/home-lang/home/issues/872) were not rerun and remain open. Corpus #876, performance #869/#873, HTTPS #875/#532 and context #871/#856 gaps remain open. Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Native filesystem request lifecycle (2026-10-10)

Native filesystem tasks now retain a request view associated with their actual Promise. Creation emits init with a tracked ID/trigger; owner-thread result conversion and settlement execute in the request’s before/after scope; cleanup emits destroy and releases ownership. Ordinary workpool, recursive readdir, copy-parent and Windows UV paths use the helper. Copy/readdir parent cleanup is deferred through result delivery and conversion errors. Shell workers and stopped script execution do not invoke new JS request hooks.

Final verification passes **25 native groups, 32 validator controls and 54/54 Debug steps**, peaking at 5914 MB. Seventeen original files validate **110 passes plus nine process checks, zero failures/skips/TODOs and 99 filtered cases**, including exact ordinary filesystem promise and copy filters. All 60 retained report outcomes reproduce expected results; original assertions/snapshots and pin hashes are unchanged. Worker filesystem shutdown and Node/Home request/continuation controls pass. Generated binding bytes match source. Initial fixture assumptions, pre-fix control failure and full-volume interruption remain visible. Obsolete Claude session logs were reclaimed while memory, credentials, source and current sessions were preserved. Pickier has zero errors and one warning.

Source: [bbc6f8dee](https://github.com/home-lang/home/commit/bbc6f8deed56390c98fca55ee47d055ded603c3f). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fs-request-hooks/manifest.json). Promise engine hooks/continuation IDs, callback-adapter request types/grouping, other native producers, wider abort/collection/shutdown and all-platform behavior remain in [#877](https://github.com/home-lang/home/issues/877). Node optimized promise APIs can use callback request jobs; Home tracks its actual promise tasks. Windows UV behavior remains unverified. Earlier #874/#872 were not rerun and remain open. Corpus #876, performance #869/#873, HTTPS #875/#532 and context #871/#856 gaps remain open. Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Native filesystem callback delivery and request context (2026-10-10)

The native filesystem binding now detects callbacks in their standard argument positions. Callback-capable constructors preserve the promise entry points and allocate no promise target in callback mode. Completion invokes the callback directly in the request’s scope, then releases task ownership. Ordinary public callback adapters, including vector reads/writes, forward their existing result shapes to this lane. Early abort callbacks use nextTick. Both request kinds restore creation-time async-local state and restore the caller after delivery.

Final verification passes **25 native groups, 32 validator controls and 54/54 Debug steps**, peaking at 5885 MB. Twenty original files validate **110 passes plus twelve process checks, zero failures/skips/TODOs and 99 filtered cases**. All 63 retained report outcomes reproduce expected results; original assertions/snapshots and pin hashes are unchanged. Node/Home callback controls, vector process checks and worker filesystem shutdown pass. Interrupted builds, bounded pre-fix failure, fixture receiver correction and cache cleanup remain visible. Guard thresholds and deadlines were preserved. Pickier retains three existing fs prefer-const errors and two warnings; the committed baseline reproduces the errors.

Source: [5fc0c84ba](https://github.com/home-lang/home/commit/5fc0c84ba8dfaf5f786b6d6206619b388a786504). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fs-callback-hooks/manifest.json). Compound rm/cp, directory/glob adapters, full grouping/receiver parity, wider abort/exception/shutdown/collection and Windows UV behavior remain in [#877](https://github.com/home-lang/home/issues/877). Promise-engine hooks/continuation IDs and other native producers remain incomplete. Earlier #874/#872 were not rerun and remain open. Corpus #876, performance #869/#873, HTTPS #875/#532 and context #871/#856 gaps remain open. Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Compound rm/opendir completion and Dir.close callbacks (2026-10-10)

Callback `rm` preserves directory validation through native callback lstat, then uses native callback rm for deletion. `opendir` performs eager stat validation and completion in the native callback lane with its existing error mapping. `Dir.close(callback)` now delivers through nextTick, so a callback throw reaches uncaughtException instead of rejecting its internal operation promise. The operation queue remains serialized.

Final verification passes **25 native groups, 32 validator controls and 54/54 Debug steps**, peaking at 5664 MB. Twenty-one unique original files, invoked twenty-two times, retain **111 passes plus thirteen process checks, zero failures/skips/TODOs and 123 per-invocation filtered cases**. All 65 retained report outcomes reproduce expected results. The unchanged opendir process file and exact rm validation selection pass; source hashes/assertions/snapshots are unchanged. Initial read-exception reference expectations were rejected and read delivery restored; those failed controls and the bounded pre-fix failure remain visible. Pickier retains three existing prefer-const errors and one warning, reproduced by baseline.

Source: [c176f88fb](https://github.com/home-lang/home/commit/c176f88fbc6fbedb9a9ffe046cd4d1e8d78ba355). [Retained journals, controls and SHA256 evidence](./bun-port-evidence/2026-10-10-fs-compound/manifest.json). **Dir still uses a lazy path-backed listing with a placeholder handle**; [#878](https://github.com/home-lang/home/issues/878) requires actual descriptors/iterators, rename identity, streaming and platform ownership. Compound cp, directory/glob grouping and full read exception/receiver semantics remain open alongside promise/native-producer work in [#877](https://github.com/home-lang/home/issues/877). Earlier #874/#872 were not rerun and remain open. Corpus #876, performance #869/#873, HTTPS #875/#532 and context #871/#856 remain open. Excluded constructor/Deno regressions remain unverified and were not rerun. Full Bun-suite and Release/ASAN/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Async resource bindings (2026-10-10)

Home now preserves call-time receivers and original function arity in `AsyncResource.bind` and its static form, including explicit null and falsy receivers. `AsyncLocalStorage.bind` captures a real resource and runs through its scope, retaining captured storage, execution identity and hook delivery. Controls also verify restoration after callback exceptions. The pre-fix arity failure and Node v26.10.0 reference remain in [the evidence manifest](bun-port-evidence/2026-10-10-async-bind/manifest.json).

Validation passes 54/54 Debug steps, 25 native groups, 32 report-validator controls and fifteen unchanged pinned upstream files: 93 cases plus eleven process checks, zero failures/skips/TODOs/filters. All 58 retained report outcomes include deliberately negative corpus controls. Pickier has zero errors and two existing warnings. General promise/native-producer hooks (#877), actual context frames (#871/#856), directory ownership (#878), earlier performance failures and full suite/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Snapshot execution scope and storage receivers (2026-10-10)

`AsyncLocalStorage.snapshot()` now captures and enters a real resource, preserving its trigger, execution identity, captured storage and before/after hooks. Controls verify forwarded arguments and restoration after callback exceptions. `run()` and `exit()` callbacks now use null receivers, including the disabled exit path. Node v26.10.0 controls and both pre-fix failures are retained in [the evidence manifest](bun-port-evidence/2026-10-10-async-snapshot/manifest.json).

Final-source validation passes 54/54 Debug steps, 25 native groups and 32 report-validator controls. Sixteen unchanged pinned originals yield 119 passed cases plus eleven process checks, zero failures/skips/filters and two TODOs. The unfiltered upstream AsyncLocalStorage file contributes 26 passes; direct-stream cancellation and WebSocket client context remain marked TODO and receive no passing credit. All 59 retained report outcomes include deliberately negative controls. Pickier reports zero errors and two existing warnings. General promise/native producers (#877), actual context frames (#871/#856), directory ownership (#878), earlier performance failures and full-suite/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### Owned directory streams (2026-10-11)

Home's `Dir` now retains real native descriptors and iterators instead of a placeholder and a full path-backed listing. Configured buffering, file kinds, recursive descriptor-relative opens, buffer names/paths and URL paths are preserved. Native work-pool operations root the handle until completion and clean up undelivered results on shutdown. Explicit close, iterator exit, GC and worker termination close actual OS descriptors; collection warnings are delivered later through the owning context. Async byte paths are copied before scheduling. The new JSC type uses the generic destructible space and keeps pinned class/global layouts unchanged.

Native configuration also declares untracked artifact probes through the build API. The pinned maker has unimplemented metadata/directory dependency handling; controls verify SDK absence, restoration and removal without stale native selection. The restored official WebKit archive's release SHA256 was checked.

[Evidence](bun-port-evidence/2026-10-11-directory-handles/manifest.json) retains the initial failures and final results: 54/54 Debug steps, 26 native groups, three configuration transitions, fourteen ABI controls (452 assertions), five Zig binding controls and 32 validator controls. Seventeen unchanged originals produce 119 passes plus twelve process checks, zero failures/skips/filters and two upstream TODOs. All 120 report outcomes include 23 deliberately negative or historical failed outcomes. The final publication binary is byte-identical to the validated binary. Pickier's three existing errors and one warning were reproduced on the committed baseline.

Windows/all-platform and Release/ASAN verification, full callback exception/receiver and resource grouping behavior remain [#878](https://github.com/home-lang/home/issues/878)/[#877](https://github.com/home-lang/home/issues/877). Earlier performance failures, context frames, corpus/HTTPS work and complete Bun-suite verification remain under [#66](https://github.com/home-lang/home/issues/66).

### Directory callback scopes and scheduling (2026-10-11)

Directory callbacks now use the native filesystem completion path. Unbuffered read callbacks execute inside their actual `FSREQCALLBACK`; close callbacks receive that request as their receiver and one error argument. Buffered reads consume the native entry buffer and dispatch callbacks through nextTick without another filesystem job. Promise overloads share the same operation queue. Null callbacks, closed read overloads, immediate close state and ordinary callback exceptions now follow the verified reference contract.

[Evidence](bun-port-evidence/2026-10-11-directory-callbacks/manifest.json) retains the rejected initial close-receiver assumption, the pre-fix Home validation failure, source/original hashes and positive/negative outcomes. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 report-validator controls and twenty-two unchanged upstream invocations: 134 cases plus fifteen process checks, zero failures/skips, two upstream TODOs and 59 filtered exclusions. All 65 retained reports preserve deliberate negative outcomes. Pickier has three existing errors and two warnings.

Repeated callback throws, every queued error combination, Windows/all-platform and Release/ASAN proof remain [#878](https://github.com/home-lang/home/issues/878)/[#877](https://github.com/home-lang/home/issues/877). Other native producers, context frames, performance/corpus/HTTPS work and complete Bun-suite verification remain under [#66](https://github.com/home-lang/home/issues/66).

### Path glob cache normalization (2026-10-11)

`path.matchesGlob` now validates and normalizes Windows patterns before cache lookup. Alternating a POSIX call and a Windows call using the same raw backslash pattern preserves the Windows separator semantics. Both public wrappers expose the expected function name and arity. [Evidence](bun-port-evidence/2026-10-11-path-glob/manifest.json) retains the Node reference, initial Home name/cache differences, final controls and unchanged-source hashes.

Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and twenty-seven unchanged originals: 168 cases plus twelve process checks, zero failures/skips/filters and two upstream TODOs. All 70 retained report outcomes preserve deliberately negative controls. Pickier has zero errors and one existing warning. Other Node/Bun glob semantic differences, the TODO fixture lifetime/lock issues, broader native/context/performance/corpus/HTTPS work and full-suite/all-platform verification remain open under [#66](https://github.com/home-lang/home/issues/66).

### FileHandle byte streams and autoClose (2026-10-11)

`FileHandle.readableWebStream()` now uses the handle's native read operations and reference counts. Byte/BYOB readers work through a byte-stream controller. The stream retains its handle until EOF, cancellation or cleanup, honors `autoClose`, and preserves caller ownership by default. Closed/closing/locked states and options are validated; non-bytes type options warn while retaining byte-stream behavior. Controls cover ordinary default/BYOB reads, empty EOF, cancellation, retained descriptors and repeated stream creation.

[Evidence](bun-port-evidence/2026-10-11-filehandle-webstream/manifest.json) retains the pre-fix failure and final source hashes. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and thirty-five unchanged originals: 168 cases plus twenty process checks, zero failures/skips/filters and two TODOs. All 78 report outcomes preserve eleven deliberate negatives. Pickier's five existing errors and one warning were reproduced on the committed baseline.

Concurrent close/read stress, stale descriptors, transfer, exhaustive error cleanup, async IDs and all-platform/Release/ASAN proof remain open with [#877](https://github.com/home-lang/home/issues/877). Other native/context/corpus/performance/HTTPS work and full Bun-suite verification remain under [#66](https://github.com/home-lang/home/issues/66).

### FileHandle options and integrated runtime migration (2026-10-12)

`FileHandle.writeFile()` forwards `flush` to the native write operation, preserving option validation and native fsync. Public filesystem helpers retain ordinary handle offsets. Descriptor initialization uses nullish fallback so zero is preserved by construction; descriptor-zero runtime behavior remains unproven. The integrated runtime also uses Zig Io for the dev-server dump writer, flushes its output, and shares registered CLI promise callbacks. Immediate and delayed `--print` controls pass.

[Evidence](bun-port-evidence/2026-10-12-filehandle-options/manifest.json) retains initial failures, integration build failures, memory admission/stop outcomes and an interrupted reporter directory. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and thirty-five unchanged upstream invocations: 168 cases plus twenty process checks, zero failures/skips/filters and two TODOs. All 157 report outcomes retain 23 negatives; 1156 archive artifacts preserve source hashes. Five existing Pickier errors and one warning remain; the changed native JS controls lint clean.

The Node descriptor-zero reference aborted and was not rerun; trigger scripts are excluded from the archive, outcome logs are retained and no runtime pass is claimed. General Promise/native producer integration, async IDs, transfer, exhaustive concurrent cleanup and platform/Release/ASAN proof remain [#877](https://github.com/home-lang/home/issues/877). Complete Bun-suite parity remains [#66](https://github.com/home-lang/home/issues/66).

### Bound FileHandle cleanup and read errors (2026-10-12)

`FileHandle.close` is an own bound arrow function, so passing it directly as cleanup preserves its receiver. Repeated detached close calls complete. Closed `read()` reports `read` as the EBADF syscall. Ordinary readLines with `autoClose: false` retains caller ownership.

[Evidence](bun-port-evidence/2026-10-12-filehandle-close/manifest.json) retains Node controls, Home baseline failures and the rejected promise-identity assumption. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and forty unchanged originals: 168 cases plus twenty-five process checks, zero failures/skips/filters and two TODOs. All 580 artifacts and 83 report outcomes preserve eleven deliberate negatives. Runtime source hashes are unchanged after integrating a TypeScript-only main update.

Pickier 0.1.71 initially scanned zero files. Explicit extensions and isolated copies ensure both changed files are scanned; baseline and final findings match at eighteen errors and 111 warnings, with zero new findings. The earlier five-error/one-warning totals do not describe this broader scan. Native FileHandle identity/ownership, transfer, general Promise hooks and exhaustive concurrency/platform proof remain [#877](https://github.com/home-lang/home/issues/877); full Bun parity remains [#66](https://github.com/home-lang/home/issues/66).

### Native FileHandle ownership and async identity (2026-10-12)

Native open completion creates a branded destructible owner for the exact opened descriptor. The owner stores its shared async ID, is the actual FILEHANDLE init resource, and exposes its live descriptor. Public getAsyncId delegates to native storage and remains stable after close. Close jobs root the owner and deliver FILEHANDLECLOSEREQ init/before/after/destroy around real completion. Synchronous and deferred public close paths retire the same owner; POSIX close errors are preserved.

GC performs native descriptor cleanup and queues its warning to the owning context. VM shutdown retires descriptors after native jobs quiesce. Transfer detaches sender ownership before receiver/restoration adoption. Ordinary canonical-path lsof controls verify abandoned GC cleanup with one warning and worker shutdown of a retained descriptor. Failed dev-fd/noncanonical observation assumptions remain retained.

[Evidence](bun-port-evidence/2026-10-12-filehandle-native/manifest.json) contains 594 artifacts and 83 report outcomes with eleven deliberate negatives. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and forty unchanged originals: 168 cases plus twenty-five process checks, zero failures/skips/filters and two TODOs. Ten source hashes remain unchanged across TypeScript-only main updates. Pickier explicitly scans three JS sources and matches the baseline at eighteen errors and 128 warnings, with zero new findings.

General Promise identity/trigger delivery, exact native stream-read resource types, exhaustive transfer/concurrency/error cleanup, Linux/Windows and Release/ASAN proof remain [#877](https://github.com/home-lang/home/issues/877). Full Bun parity remains [#66](https://github.com/home-lang/home/issues/66).

### Native FileHandle transfer audit (2026-10-12)

The worker-only in-band FileHandle marker conversion remains a workaround. A passing unchanged worker fixture establishes one process check, not native host-object structured-clone parity. Same-thread structuredClone, graph identity, transactional detachment and undelivered payload cleanup remain required.

An unpublished native prototype uses JSC private branding and an out-of-band descriptor payload. The Node ordinary reference passes; Home's prototype control crashed and receives no pass credit. It was not rerun. Static review found an empty-value branding hazard and added an explicit nonempty/object guard. The prototype is preserved locally; it is excluded from published main. Crash-trigger source and prototype patch are excluded from the audit archive.

[Audit evidence](bun-port-evidence/2026-10-12-filehandle-transfer-audit/manifest.json) retains the baseline, reference/crash outcomes and static findings. Native transfer remains incomplete under [#877](https://github.com/home-lang/home/issues/877), alongside the full [#66](https://github.com/home-lang/home/issues/66) goal.

The defensive prototype compiles 54/54 Debug steps, but receives no runtime feature credit.

### Resource timing option conversions (2026-10-12)

The Node perf_hooks facade delegates setResourceTimingBufferSize to the owned global native API. Fractional and string sizes follow WebIDL unsigned-long conversion, and global/Node calls share the same buffer limit. Named clearResourceTimings converts ordinary values to strings before exact-name filtering; numeric and toString object names clear the matching resource entry.

[Evidence](bun-port-evidence/2026-10-12-resource-options/manifest.json) retains Node controls, Home's pre-fix numeric-name failure, source hashes and 573 artifacts. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and forty unchanged upstream invocations: 168 cases plus twenty-five process checks, zero failures/skips/filters and two TODOs. All 83 replayed report outcomes preserve eleven negatives. Pickier explicitly scans three sources and matches baseline three errors and 61 warnings, zero new findings. Runtime source hashes remain unchanged across build-test/CI-only main updates.

The legacy zero-argument markResourceTiming assertion remains [#874](https://github.com/home-lang/home/issues/874); it was not weakened or credited. Full native performance/fetch parity and all-platform/Release/ASAN proof remain [#873](https://github.com/home-lang/home/issues/873)/[#869](https://github.com/home-lang/home/issues/869). Full Bun parity remains [#66](https://github.com/home-lang/home/issues/66).

### Promise watcher iteration and cleanup (2026-10-12)

Promise fs.watch returns a genuine lazy async generator with direct next/return/throw and self async-iterator identity. Native watcher creation occurs when iteration begins. File URLs use fileURLToPath and Buffer paths retain native byte identity. Pre-aborted signals open no watcher; active abort preserves its reason as the AbortError cause. Native close/error, iteration exit and cleanup close native state, remove the signal listener and clear the FIFO through one finally scope.

Options validate persistent, recursive, signal, encoding, maxQueue and overflow. The queue has a default limit of 2048 with Node's overflow error code/message or warning behavior. [Evidence](bun-port-evidence/2026-10-12-watch-iterator/manifest.json) retains initial Home URL rejection and Node Buffer-encoding/startup-event assumption failures. The refined UTF8 named-event control passes on Node and Home.

Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and forty-four unchanged originals: 168 cases plus twenty-nine process checks, zero failures/skips/filters and two TODOs. Four added originals cover glob, regexp, function and mixed watcher ignore options. All 603 artifacts and 87 replayed reports preserve eleven deliberate negatives. Explicit Pickier scans retain eighteen baseline errors and reduce 111 warnings to 109, with zero new findings.

Queue flooding/stress, every overflow/error combination, abort stopPropagation resistance, native watcher hook identity and all-platform/Release/ASAN proof remain unverified or incomplete. Buffer/string option extensions are not claimed as Node parity. General native producers/Promise hooks and FileHandle transfer remain [#877](https://github.com/home-lang/home/issues/877); full Bun parity remains [#66](https://github.com/home-lang/home/issues/66).

### Protected cancellation and promise interval lifetimes (2026-10-12)

Promise watchers and promise timeout/immediate operations use propagation-resistant disposable abort subscriptions. An earlier user listener calling stopImmediatePropagation no longer prevents cancellation. Abort closes/cancels the real native producer, preserves AbortError cause, and settlement/finally disposes the listener.

Promise intervals are real lazy async generators. Queued next calls serialize, pending ticks are preserved, and return/throw/abort reach terminal iteration while finally clears the native interval and its subscription. Timeout/interval expose arity two; omitted delay retains the native default. Controls verify two queued reads, terminal return state, abort cause and listener counts returning to baseline.

[Evidence](bun-port-evidence/2026-10-12-protected-cancellation/manifest.json) retains Home's baseline missed rejection, Node controls, source/pin hashes and 645 artifacts. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and fifty-two unchanged originals: 179 cases plus thirty-five process checks, zero failures/skips/filters and two TODOs. Original --no-warnings timer flags are applied. All 95 report outcomes preserve eleven deliberate negatives. Explicit Pickier scans retain eighteen baseline errors and reduce 126 warnings to 117, with zero new findings.

Every abort/error ordering, native Promise hook/trigger integration, watcher overflow lifecycle/stress, FileHandle transfer and all-platform/Release/ASAN proof remain [#877](https://github.com/home-lang/home/issues/877). Full Bun parity remains [#66](https://github.com/home-lang/home/issues/66).

### Scheduler contract and opaque timer payloads (2026-10-12)

The timer-promises scheduler has the actual Scheduler class prototype and an illegal public constructor. Its branded singleton is allocated with Reflect.construct, matching Node's design. yield/wait expose correct names and arity, reject foreign receivers, and use the actual native promise immediate/timeout operations. yield ignores incoming result/options arguments and resolves undefined.

Promise timeouts capture their result value directly instead of concatenating/spreading it. Ordinary payload identity is preserved without accessing Symbol.isConcatSpreadable. Node/Home controls verify prototype, construction, receiver checks, argument/result semantics, names/arity and opaque values. Home's baseline stops at the plain-Object Scheduler mismatch; no pre-fix opaque-value runtime failure is claimed.

[Evidence](bun-port-evidence/2026-10-12-scheduler-contract/manifest.json) retains 643 artifacts and 95 report outcomes with eleven deliberate negatives. Validation passes 54/54 Debug steps, 26 native groups, fourteen ABI controls (452 assertions), 32 validator controls and fifty-two unchanged originals: 179 cases plus thirty-five process checks, zero failures/skips/filters and two TODOs. Two source hashes match tested bytes. Explicit Pickier scans match thirteen baseline errors and 74 warnings, zero new findings.

General Promise identity/trigger hooks, every cancellation/error ordering, FileHandle transfer, watcher overflow lifecycle and all-platform/Release/ASAN/full-suite proof remain [#877](https://github.com/home-lang/home/issues/877)/[#66](https://github.com/home-lang/home/issues/66).

### Native VM context memory attribution (2026-10-12)

vm.measureMemory no longer duplicates whole-heap current/peak ranges for every context. Native full-collection analysis records JSC's marked nodes and references, stops traversal at other realm globals, and measures engine cell costs plus deduplicated backing capacity. Indexed array capacity is included; the first implementation omitted it and failed the unchanged unequal-allocation control. Exclusive, shared and unattributed weights produce estimates and ownership ranges. These are JSC graph-based measurements, not claims of exact V8 byte equivalence.

Default requests wait for a full collection; eager requests trigger one. Delivery posts to the owning context, overlapping promises retain their own results, and process/worker/test-realm retirement cancels native requests before heap teardown. Ordinary controls verify unequal allocations, bounds, collection timing, overlapping requests and shutdown.

[Evidence](bun-port-evidence/2026-10-12-vm-memory/manifest.json) retains 1676 artifacts and 251 report outcomes, including 26 negatives. Final integrated validation passes 54/54 Debug steps, 27 native groups, fourteen ABI controls (452 assertions), 32 validator controls and fifty-five unchanged originals: 179 cases plus thirty-eight process checks, zero failures/skips/filters and two TODOs. Ten source hashes match tested bytes. Explicit Pickier scans retain one existing error and eleven warnings with zero new findings; formatting and docs paths pass.

Integration exposed a native dispatcher bug: multiple corpus targets were all rewritten beneath the first mirror root. Mixed-root calls now preserve caller context and distinct roots. The original regression arguments/assertions are restored and pass. The incorrect selector-only diagnosis, both failed group attempts and a stale-cache build failure remain retained.

The separate evaluated-context retirement assertion remains failed. An unused context collects, while an evaluated context remains reachable even in a control that never measures memory; installed Bun shows the same retention. The native graph reports the live context instead of suppressing it. [#885](https://github.com/home-lang/home/issues/885) tracks its owner/lifetime repair; [#870](https://github.com/home-lang/home/issues/870) remains open. Copy-on-write/shared backing proof, every memory type, profiler interactions and all-platform/Release/ASAN/full-suite verification remain incomplete under [#66](https://github.com/home-lang/home/issues/66).

### Native CLI CPU and heap profile output (2026-10-12)

The native run path now applies parsed CPU/heap profiling options. CPU sampling starts under the JSC API lock before entry evaluation, and the existing idempotent VM exit hooks stop/export it and write requested JSON/Markdown profiles. Heap exit hooks generate actual JSC/V8 heap data, write the selected format, and report its path. Both formerly empty writers now preserve Bun filenames, custom names/directories, dual CPU formats, nested-directory retry behavior and native string ownership.

Validation passes 54/54 Debug build steps, sixteen cases across both unchanged pinned Bun profiling originals, five native groups (profiling, VM memory, corpus CLI, async context and worker shutdown), fourteen ABI controls with 452 assertions and 32 report-validator controls. The native profiling check verifies nonempty samples, sampled function names, sample/node references, JSON/Markdown output, nested destinations and explicit process.exit heap output. Pickier and Zig formatting pass. [Evidence](bun-port-evidence/2026-10-12-cli-profiling/manifest.json) retains exact original identities and the separate VM retention investigation.

This does not resolve #885: the last evaluated VM sandbox remains live. Refined native probes show the observed JIT-worklist code roots belong to the host realm, so those roots alone do not establish the retained sandbox's owner. Full-suite, Release/ASAN and Linux/Windows profiling proof remains incomplete.

### Persistent VM sandbox identity and event-loop forwarding (2026-10-12)

`Script.runInNewContext` now registers fresh sandboxes in the native context map and reuses existing native realms. Later Script/module evaluations preserve lexical declarations and built-in identity. Existing afterEvaluate contexts retain their own microtask queue/checkpoint. The unchanged ordinary control first fails Home's isContext assertion while Node passes; the repaired native control passes all identity, lexical-state and checkpoint assertions.

`EventLoopHandle.enter/exit` now forwards JS handles to the real nesting-aware event-loop checkpoint, with the upstream mini-loop no-op behavior. The platform-event-loop alias is restored. Validation passes 54/54 Debug steps, twenty-eight native groups, seven byte-identical original VM process checks, fourteen ABI controls (452 assertions) and 32 report-validator controls. Pickier/formatting/docs checks pass. [Evidence](bun-port-evidence/2026-10-12-vm-context-reuse/manifest.json) preserves 51 report outcomes, including eleven deliberate negatives and the baseline reuse failure.

The separate last-context retirement gap #885 remains unresolved. This change does not filter live contexts, flush caches or weaken its lifetime assertion. Native checks do not prove every EventLoopHandle caller or Windows path; Release/ASAN/all-platform and full Bun-suite work remains incomplete.

### VM context option mapping and access order (2026-10-12)

Existing contexts now return before creation options are accessed, both in the JavaScript facade and native createContext. The baseline read ignored getters three times; the unchanged control now observes zero reads, matching Node. Module new-context evaluation maps contextName/contextOrigin/contextCodeGeneration to creation options. Native Script execution uses those same names rather than consuming unrelated name/origin fields. Native createContext validates import callbacks while preserving the default-loader constant; Script execution options retain the Script-owned callback.

Validation passes 54/54 Debug steps, the Node/Home ordinary options control, twenty-eight native groups, twelve byte-identical original VM process checks, fourteen ABI controls (452 assertions) and 32 report-validator controls. [Evidence](bun-port-evidence/2026-10-12-vm-context-options/manifest.json) retains 56 report outcomes, including eleven deliberate negatives and the baseline getter-count failure. Explicit Pickier scans of both files report zero errors and the same single preexisting quotes warning, with no new findings. Documentation paths pass.

This does not establish inspector context names/origins, every import lifetime, all-platform/Release/ASAN or full-suite completion. Last-context retirement #885 and native memory completeness #870 remain open.

### Function-local VM extension scopes and parsing realms (2026-10-12)

`compileFunction` no longer installs contextExtensions on the realm's global scope. The compiled function retains its own with-scope chain, and the generated executable carries the scope taint for parsing/cache lookup. Subsequent realm evaluation and ordinary compiled functions cannot see those bindings; retained functions still see live extension changes. Function construction now uses the parsing realm, preserving Function.prototype identity. Special contexts use the shared native context lookup. Options/import callback validation and context-extension index labels are corrected.

Validation passes 54/54 final Debug steps, the ordinary Node/Home scope control, twenty-eight native groups, sixteen unchanged original VM process checks, fourteen ABI controls (452 assertions) and 32 report-validator controls. [Evidence](bun-port-evidence/2026-10-12-vm-function-scope/manifest.json) retains sixty report outcomes, including eleven deliberate negatives, the baseline scope leak and the first variant's prototype-identity failure. Explicit Pickier scans report zero errors/warnings; docs paths pass.

The initial Node v26.10.0 reference aborts in native ContextifyFunction::CompileFunction on the nullable-extension case. Its logs are preserved, that fixture is not rerun or published as an executable source, and it receives no pass credit. Nullable/proxy extension completeness, callback ownership cycles, last-context retirement #885, every memory type, all-platform/Release/ASAN and full-suite proof remain incomplete.

### VM cache roundtrips and exception-safe measurement delivery (2026-10-12)

compileFunction cache consumption and production are now independent requests. Supplied cache input no longer suppresses producing actual engine cache bytes. Program/module serialization derives its external with-scope cache-key flag from the executable; source strict directives remain source-derived. Complete runtime-generated function/module caches roundtrip, and consuming function code with another extension object binds that new environment without leaking extension values into realm evaluation.

The initial broader native run aborted in HomeVMMeasurement::rangeObject during worker termination. The diagnostic and disassembly identify an array-construction exception path returning null before an indexed access at offset 4. Range/result construction now checks fallible allocations and writes before using results. Delivery retires requests for terminated owners without clearing engine termination. The unchanged VM memory shutdown regression passes both the focused check and guarded broader batch; its earlier abort is retained separately.

Validation passes 54/54 final Debug steps, twenty-eight native groups, seventeen unchanged original VM process checks, fourteen ABI controls (452 assertions), 32 report-validator controls, and ordinary Node/Home cache controls. Explicit Pickier scans report zero errors/warnings; docs paths pass. [Evidence](bun-port-evidence/2026-10-12-vm-cache-roundtrip/manifest.json) retains 122 report outcomes, including 22 deliberate negatives, compile failures, the worker abort and a disk stop. Invalid/cross-version cache input, every termination schedule, callback cycles, last-context retirement #885, all-platform/Release/ASAN and full-suite proof remain incomplete.

### VM-owned native CPU profiler state (2026-10-12)

Home now owns the complete native CPU profiler implementation in its ABI-matched unified source. Running state, wall-clock start timestamps and sampling intervals are keyed by the actual JSC VM. CLI and inspector entry points use explicit VM contracts. Shutdown exports requested CLI profiles first, then stops/removes native state. The legacy C ABI remains available through owner-thread adapters; the public profiler header is byte-identical to the pinned external ABI.

The baseline worker Session disconnect stopped the parent profiler on Home while Node passed. The ordinary repaired control preserves parent samples across both an idle worker disconnect and an active profiling worker's natural exit. The maintained native profiling test also requires a sampled parent function name after that activity.

Validation passes 54/54 Debug steps, twenty-eight native groups, twenty unchanged selected files with 54 passed cases plus seventeen process checks, fourteen ABI controls (452 assertions), and 32 report-validator controls. Explicit Pickier scans and Zig formatting pass; docs paths pass. [Evidence](bun-port-evidence/2026-10-12-profiler-owner/manifest.json) preserves 64 report outcomes with eleven deliberate negatives and the baseline isolation failure.

Six pinned inspector assertions cover unsupported or partial behavior, including open/close/wait stubs and connectToMainThread behaving as connect; these receive no implemented-feature credit. Full native inspector session/protocol dispatch, same-VM per-session profiling agents, notifications, worker attachment, CLI URL/wait lifecycle, legacy same-thread multi-VM callers, Release/ASAN/all-platform and full-suite proof remain incomplete under #428/#66. Memory completeness #870 and context retirement #885 stay open.

### Profiler generation inputs and native inspector investigation (2026-10-12)

The native module generator now declares HomeCPUProfilerState.h and BunCPUProfiler.cpp as content inputs. Header-only/source-only marker probes each regenerate the copied owned input, then restore its bytes and regenerate clean output. The native-runtime-modules target invokes the same generator without C++ compilation or executable linking. The final 54/54 build keeps the restored/tested binary byte-identical; maintained profiling, VM memory/shutdown, corpus dispatch, fourteen ABI controls and 32 validator controls pass.

The native inspector transport investigation uses the actual JSC FrontendChannel/controller. Runtime evaluation and independent response-ID routing work in the prototype, but unchanged Node-compatible notification assertions fail: the bare JSC global runtime agent emits no executionContextCreated event on Runtime.enable. JSC also lacks the CDP Profiler domain used by the maintained module. No event or profile response is fabricated. The incomplete native transport is retained on a recovery branch and excluded from main; the published inspector/profiler runtime contracts are restored.

[Evidence](bun-port-evidence/2026-10-12-inspector-session-investigation/manifest.json) preserves compile errors, stale generation, native evaluation/routing success and notification failures. Inspector context lifecycle/Profiler agents, same-VM session ownership, worker attachment and enabled URL/wait lifecycle remain open in #428. This investigation and generation fix receive no full inspector or full Bun-suite completion credit.

### Native local inspector sessions and sampled profiler agents (2026-10-12)

Session now owns a GC-traced native FrontendChannel and dispatches actual commands to JSC's inspector controller. Native request-ID translation isolates responses across sessions; queued messages deliver notifications and support nested posts/callback disconnect. Runtime.enable reports the actual registered owner context ID/global name. Inspector and profiler state retire on process/worker shutdown and test-global replacement. Bun's synchronous no-callback result extension and main-thread convenience are preserved through actual native dispatch; worker-to-main attachment remains explicitly unsupported.

The native Profiler adapter consumes verified engine stack traces under the sampler lock with GC deferred, retaining only immutable data afterward. Profiles derive sampled nodes, definition locations, source IDs/URLs, integer microsecond timing and hit counts from those traces. VM-keyed owner-thread brokers preserve independent session start/stop boundaries and active sampling intervals. CLI-profiler coexistence, complete VM-context enumeration and full CDP/WebKit schema parity remain incomplete.

Home owns the complete pinned JSC inspector-controller implementation with unchanged SDK header layouts. Teardown clears non-owning checked agent/console references before destroying the agent registry; agents remain enabled until the last frontend disconnects. The initial worker teardown abort and the earlier 240-second memory deadline are preserved. Final focused and broader worker/memory checks pass; the deadline's precise cause is not claimed resolved.

Validation passes 56/56 Debug steps, all twenty-eight native groups, positive evaluation/notification/routing/reentrancy/reconnect/session sampling controls, fourteen ABI controls (453 assertions), and 32 report-validator controls. Twenty unchanged original files retain **53 passed cases, one failed unsupported-method expectation, plus seventeen process checks**, zero skips/TODOs/filters/retries. The failing test expects Runtime.evaluate to remain unsupported; it stays unchanged and receives no pass credit. [Evidence](bun-port-evidence/2026-10-12-inspector-agents/manifest.json) retains 148 report outcomes with 25 negatives and all compile/API/lifecycle/disk failures. Explicit Pickier matches zero errors/ten existing warnings, zero new findings; formatting/docs paths pass.

Worker attachment, enabled open/close/URL/wait lifecycle, debugger pause/resume, all realms, CLI/session profiler coexistence, coverage, tamper-resistant primordials, every shutdown schedule, Release/ASAN/all-platform and full Bun-suite proof remain open under #428/#66. Context retirement #885 and memory completeness #870 stay open.

### CLI/inspector profiler ownership investigation (2026-10-12)

The bounded Node control preserves before/during/after CLI samples while an inspector session records only its own workload. Current verified Home rejects session startup while CLI profiling owns the sampler. A native record/owner-sharing implementation and maintained regressions are preserved on `codex/profiler-sharing-unverified` at `0ebc3c20842550713a86b30e786d6ab65e00a201`, excluded from main pending a completed build and runtime checks. Eight normal guarded Debug attempts stopped for shared disk (seven) or host memory (one), despite substantial inactive cache/log cleanup. Native compilation progress earns no runtime pass credit. [Evidence](bun-port-evidence/2026-10-12-profiler-sharing-investigation/manifest.json) retains the Node success, previous Home failure, source patch and all guard outcomes. The prior verified inspector checkpoint and #886 conflict remain unchanged; #428/#66 stay open.

### CLI and local inspector share native CPU samples (2026-10-12)

CLI and local inspector profiler owners now register independently against the VM's JSC sampler. Verified traces become native value records under deferred GC: retained records contain strings, source-definition/sample locations and timestamps, without executable/provider/cell pointers. CLI JSON and Markdown preserve the full native owner's sample window. Inspector sessions retain independent start boundaries and immutable batches. The sampler uses the shortest requested active interval and continues when a session stops or disconnects. VM cancellation retires retained state and pauses the sampler.

Maintained controls cover CLI before/during/after sampled workload identities in JSON and Markdown, separate repeated-session windows at different intervals, and explicit process exit with a session still active. Existing independent-session, worker, reentrancy/routing and frontend lifecycle controls also pass. The initial second-window assertion failed because JSC attributed inlined work to the common wrapper; distinct top-level window workloads preserve meaningful sample-identity assertions without changing runtime flags. Both outcomes remain in evidence.

The Debug build succeeds at 56/56 steps. The twenty unchanged original files retain 53 passed cases, one failed unsupported Runtime.evaluate expectation and seventeen process checks, with no skips/TODOs/filtering/retries. The #886 conflict receives no pass credit. Full-suite, complete realms, worker-to-main attachment, coverage, precise sampling cadence measurements, Release/ASAN/all-platform and every profiler ownership schedule remain unproved. The earlier eight guarded build failures are preserved in the linked investigation.

[Verified profiler-sharing evidence](bun-port-evidence/2026-10-12-profiler-sharing/manifest.json) preserves the completed source, 438 artifacts and 64 replayed report outcomes including twelve negatives. All twenty-eight native groups, fourteen ABI controls (453 assertions) and 32 validator controls pass. Pickier reports zero errors/warnings for the changed regression; documentation paths pass.

### Inspector VM realm investigation (2026-10-12)

Node's ordinary local inspector control enumerates named VM contexts with origins and evaluates through `contextId`; verified Home reports only its owner context and fails that control. The pinned JSC runtime agent explicitly supports one global per controller. Weak native realm metadata, original-order name/origin capture, owner-loop retirement and per-realm controller/opaque-object routing are drafted on `codex/inspector-realms-unverified` at `a7b7b86ab72869ceb1592c5b9f75a30da388e5bd`, excluded from main. The first compile found a helper namespace mismatch; its repair and subsequent disk-admission refusals are preserved. No new runtime pass credit. [Evidence](bun-port-evidence/2026-10-12-inspector-realms-investigation/manifest.json) retains Node success, current Home failure, exact recovery hashes and diagnostics. Remote-object groups/arguments, controller roots, retirement/owner teardown and broader verification remain under #428/#66; #885/#886 stay open.

Inspector realm lifecycle/routing follow-up is preserved on recovery source `753992ce52b1129779b0a62f0efdc6b179e9b072`: identity-checked deferred retirement, owner teardown registry cleanup, nested object-ID unwrapping, object-group forwarding, explicit empty metadata names and owner-context dispatch. [Evidence](bun-port-evidence/2026-10-12-inspector-realm-lifecycle-investigation/manifest.json) retains the prepared controls and resource outcomes. The admitted build stopped at 427 MB free (512 MB critical floor), including supervisor cleanup of an escaped compiler child; preceding admission refusals remain failures. No completed executable or runtime pass credit. The recovery branch stays excluded from main until native roots, protocol/teardown behavior and full required regressions are verified under #428/#66.

Inspector realm build follow-up preserves recovery source `b0c7b30b4f801332f29f8e830e9f4427a5cf5b6d`, including a common native execution-context identity allocator and repaired JSON `Ref<Value>` access. [Evidence](bun-port-evidence/2026-10-12-inspector-realm-build/manifest.json) records the initial 50/56-step compile failure and the repaired build's enforced disk stop at 509 MB free. More than 6 GiB of old native object duplicates were removed, with recent/active/protected producers preserved and cache manifests invalidated normally. No completed repaired executable or runtime pass credit; the recovery branch remains excluded from main. Repeated shared-volume exhaustion prevents validation until stable build headroom is available. #428/#66 remain open.

### Native realm controls and metadata repair (2026-10-13)

Recovery source `b0c7b30b4` completes 56/56 Debug steps and passes the ordinary Home control that enumerates before/after named VM realms with their origins and evaluates in the requested realm. All four Node controls pass. The next Home metadata/disable/re-enable control aborts at address `0x5`; code inspection finds `isString()` called on an empty metadata lookup. Explicit empty-value guards are preserved on pushed recovery source `6dba78586157d8bc3f708e4270cc00850ec100c7`. The repair build stopped after eight failed memory measurements, so no repaired runtime credit is claimed. [Evidence](bun-port-evidence/2026-10-13-inspector-realm-controls/manifest.json) retains both measurement stops, the completed build, passing evaluation and abort. Realm source stays excluded from main pending metadata/object/lifetime and broader regression proof. The installed investigation binary is unverified recovery output and must not credit restored main source without rebuilding.

### Inspector metadata repair and remote-object diagnosis (2026-10-13)

Recovery source `6dba78586` completes 56/56 Debug steps and passes both named-realm evaluation and the unchanged metadata disable/re-enable control. The empty metadata lookup crash is repaired. The next object control aborts at `0x10`; native crash frames identify `unwrapInspectorObjects`, where ordinary parameters without `objectId` query a populated string map with a null key. Recovery source `aac562b7cac36c393f277e922873f171c50d0bed` preserves guards for both null-key lookups plus maintained metadata/evaluation/object/getter regressions. Pickier reports zero errors/warnings. [Evidence](bun-port-evidence/2026-10-13-inspector-metadata-repair/manifest.json) retains metadata passes and the separate object abort. The object repair build is queued behind a live shared qualification run at publication; no repaired object/runtime or complete-feature credit. Realm source remains excluded from main pending object/lifetime and full regression proof.

### Atomics, SharedArrayBuffer, and BroadcastChannel admission (#810)

All six unmodified upstream corpus files (`js/web/atomics.test.ts` 28/28, `regression/issue/atomics-waitasync-wtftimer-uaf.test.ts` 2/2, `js/node/test/parallel/test-atomics-wake.js` PASS, `js/web/broadcastchannel/broadcast-channel.test.ts` 11/11, `js/web/broadcastchannel/broadcast-channel-worker-gc.test.ts` 4/4, and `js/web/broadcastchannel/message-event-init-gc.test.ts` 1/1 — **47/47 passing assertions, 0 fail, 0 skip**) now pass unmodified on `zig-out/bin/home-tool` after adding top-level `await` in `-e`, `MessageEvent.prototype.initMessageEvent` with subclass prototype preservation, Web `Worker` (`file://` and `blob:` URLs with channel teardown on `terminate()`), `BroadcastChannel` `ref`/`unref`/`util.inspect.custom`, and unconditional `node:net` `getDefaultAutoSelectFamilyAttemptTimeout` exports.
