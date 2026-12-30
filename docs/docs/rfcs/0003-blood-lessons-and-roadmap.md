---
description: "RFC 0003 comparing Home against Blood (blood-lang.org / anomalyco/blood v0.0.26) across 24 engineering dimensions and establishing a 6-track roadmap including Pickier lint unification."
---

# RFC 0003: Lessons from Blood (`blood-lang.org`) and Multi-Track Adoption Roadmap

- **Status**: Accepted Roadmap RFC
- **Date**: 2026-12-29
- **Related**:
  - [RFC 0001: Machine Number Types and Fixed-Layout Structs](./0001-sound-machine-types.md)
  - [RFC 0002: Contracts, Proof Obligations, and Verified Compilation](./0002-contracts-and-proof-verification.md)
  - [Home Sound TypeScript Mode (`home.sound`)](../SOUND_MODE.md)
  - [Home Technical Decisions](../DECISIONS.md) (`D001`, `D003`, `D004`, `D006`, `D008`, `D010`, `D011`, `D014`, `D015`, `D018`)
  - [Architecture Invariants](../INVARIANTS.md)
  - External reference: [Blood (`anomalyco/blood`, v0.0.26)](https://blood-lang.org/)

## Motivation & Positioning

Blood (`anomalyco/blood`) demonstrates how a modern GC-free systems language can achieve sub-second incremental verification, lifetime-free ownership safety, zero-cost compile-time capability injection, deterministic OS simulation, and exceptionally productive human + AI-agent tooling.

At the same time, Home maintains decisive structural advantages that Blood does not have:

- **Drop-in TypeScript compiler (`home tsc`) + `home.sound` + RFC 0001** (outperforming `tsc 7.1` on 16/20 workloads with 98.2%+ conformance and opt-in sound machine types).
- **Whole-program JS/TS AOT (`home compile --aot --trim`, `--pure-native`) + unified runtime** with zero-copy `SharedStruct` across JS workers and Home-native OS threads (`D014`).
- **Zero-external-toolchain direct native x86-64/AArch64 and freestanding OS kernel codegen (`D008`)** without requiring Clang/LLVM or `wasm-ld` on user machines.
- **~358 KiB client-side WebAssembly compiler** and familiar TS/Rust ergonomics (`import`/`export`, immutable-by-default `let`, `dyn` traits, closures, operator overloading, `Result<T, E>`).
- **Formal contract discharge trajectory (`RFC 0002`)** aiming past runtime-only contract assertions toward static discharge and explicit `*.verdict.axioms` ledgers.

This RFC captures every feature from Blood that strengthens Home, records explicit non-goals, and maps adoption across six concrete tracks.

---

## 1. Feature-by-Feature Comparison (24 Dimensions)

| # | Dimension | Blood (`v0.0.26`) | Home Baseline & Target Direction |
|---|---|---|---|
| 1 | **Ownership & Borrowing** | 16-rule lifetime-free spec: `view T`, `Vec<view T>`, `from { a, b }`, interprocedural per-field mutation summaries, temporary-empty `mut` places, arg-0 `mut` eval order (`v.push(v.len())`), arena escape checks. | Upgrade `packages/safety/src/borrow_checker.zig` (`D001`/`D010`) with per-field mutation summaries, `view T`, temporary-empty `mut` places, and scoped arena escape checks. |
| 2 | **Linear Types & Cleanup** | `linear struct` (must-consume-once), `?Discard` generic bound, `defer` + infallible `errdefer`. | Add `errdefer` and `linear` must-consume tracking for `Fd`, `Task`, `Shared`, `Channel`, and kernel handles. |
| 3 | **Memory Layout & Niches** | 24B `buf<T>` with `CAP_LIMIT = 1 << 48` capacity niche, 23B inline SSO `str`, `NonZeroU64`/`NonMaxU32`, dense generational `SlotMap<T>`. | Add `SlotMap<T>`, `NonZero`/`NonMax` niche types, and `CAP_LIMIT` capacity-niche invariants. |
| 4 | **Allocator Debug Modes** | `BLOOD_RT_SCRUB=1` (`0xDD`), `BLOOD_RT_NOCACHE=1`, `BLOOD_RT_GUARD=1`, idle slab trimming. | Add `HOME_RT_SCRUB`, `HOME_RT_NOCACHE`, `HOME_RT_GUARD`, and slab burst trim to `packages/codegen/src/native_allocator.zig`. |
| 5 | **Typed Effects & Capabilities** | Static zero-cost `service`, `layer`, `needs { S }`, `provide { L } { ... }` (composable wrappers, LIFO drop, `shareable`). | Add compile-time `needs`/`provide` capabilities in lexer/AST/parser/types; empty `needs {}` enforces `RFC 0002` contract purity. |
| 6 | **Package Capability Sandboxing** | Fetched deps default to `caps: []` and `allow_ffi: false`; root `Dep` and transitive `Grant { via }` checked statically; fetched deps can never use `unsafe` raw pointers. | Add `caps`, `allow_ffi`, `allow_callbacks`, and transitive `grants` validation to `packages/pkg/` and `home check`. |
| 7 | **Contracts, Refinements & Prover** | Refinement types (`type P = u64 where self <= 100`), deterministic `compiler/prove` (`Mode.Infer` -> `Mode.Check` minting `VerifiedUnit`), zero `assume`, zero prod SMT, zero-search witness replay oracle. | Extend `packages/types/src/contract_verifier.zig` (`RFC 0002`) with refinement `where` types, fail-closed `VerifiedUnit` tokens, and a standalone zero-search witness replay oracle. |
| 8 | **Resource Budgets & Overflow** | `@budget(max_steps, max_heap_allocs, max_buffer_copies)` + per-fn `@overflow(wrap\|trap)`. | Support `@budget(...)` (comptime caps & zero-alloc tests) and `@overflow(wrap\|trap)` complementing `D006`. |
| 9 | **Language Ergonomics** | `if x is .V(v)`, `let .Some(v) = x else { return }`, leading-dot enum inference, `internal/` visibility, non-fused float + `fma`, `{ CONST }` binding guard. | Adopt `let ... else`, `is` pattern expr, `internal/` visibility, and contract/pattern shadowing guards. |
| 10 | **Query Engine & Store** | Pure tracked queries, 256-bit length-framed/variant-tagged BLAKE3 keys, external `~/.cache/blood` with auto-LRU + `cache prune`, env-var drift guard, dropped `blood daemon` (`#9314`). | Wire `packages/query/src/query.zig`, external pruned `~/.cache/home` (`home cache prune`), framed 256-bit cache keys, and revise `D011` to favor standalone store-backed CLI over a compiler daemon. |
| 11 | **Testing & Shrinking** | Impact-based test skipping, `std.Tape` property shrinking, `bt1_` replay tokens, `--seed`/`--seeds`/`--fuzz`/`--replay`/`--failed`/`--slowest`/`--trace`. | Add `Tape` + shrinking + `hm1_` replay tokens and impact-based skipping to `packages/testing/`. |
| 12 | **Deterministic Simulation** | `SimFs` (two-tier `live`/`disk` crash-consistency + fault injection), `SimNet`/`SimPoll` (partitions, jitter, drops), `Tasks.Deterministic` + `SimClock`. | Add deterministic virtual clock (`SimClock`), `SimFs`, and `SimNet` simulation primitives. |
| 13 | **Model Checking (`verify`)** | Pure-language `Model<S, A>`, `Symmetric<S>`, 5-way `Proof<A>`, `explore`, `liveness`, `conform`, `linearizable`, `ReachTracker`, `breaks`. | Build `verify` primitives for finite state exploration, anti-vacuous `ReachTracker`, and linearizability checks. |
| 14 | **Structured Concurrency** | `scope`, `fork` (linear `Task`), `all`, `race`, `race_ok`, `with_timeout`, `CancelToken`, `par_for_chunks_mut`, closure-scoped `Mutex`, `CachePadded`. | Fix polling `raceAll` in `packages/async/src/structured.zig`; add event-driven cancellation, `with_timeout`, `par_for_chunks_mut`, and `CachePadded<T>`. |
| 15 | **Metaprogramming & SoA** | Pure `@budget`-bounded `@deriver` over arena `std.meta.Schema` + `quote` + `@derive(SoA)` (`T.SoA`, `View`, `Ref`, `Iter`) + `show --expanded`. | Add sandboxed comptime derivers and `@derive(SoA)` resolving `Q004`. |
| 16 | **Unified Linting** | ~65 typed semantic/perf/test-quality/cache-key rules + overlay-checked `--fix`. | **Reuse `~/Code/Tools/pickier`** (`D018`): wire Pickier's native Zig lint engine directly into `home lint` + add `.home` semantic/perf/test-quality rules with overlay-verified `--fix`. |
| 17 | **CLI & AI-Agent DX** | `map`, `show --callers/--expanded`, `guide`, `lint --dead`, global `--json`, `SKILL.md`, opt-in `BLOOD_CALLS`. | Add `home map`, `home show`, `home guide`, `home lint --dead`, global `--json`, `--self-profile`, `HOME_CALLS`, and `skills/home/SKILL.md`. |
| 18 | **Profiling & Benchmarks** | `--self-profile`, `profile --lines/--asm/--alloc/--static/--prove/--save/--compare/--against`, `bench --save/--compare`. | Add `--self-profile`, `home profile --save/--compare/--prove`, and `home bench` with `Bencher`/`black_box`. |
| 19 | **Dev vs Release Codegen** | Fast direct dev backends vs optimized release builds. | Expose fast `--dev` direct codegen mode vs `--release` optimizer + LTO within `D008`. |
| 20 | **FFI & Generational Hot Reload** | `--emit cdylib\|staticlib\|dylib`, `--emit-header`, `--rt-prefix`, `@export` boundary checks, generational `std.hot` handle table + `--state-type`. | Add `std.hot` generational handle table, `--emit-header`, `--rt-prefix`, and `@export` entry guards. |
| 21 | **Wasm Size Discipline** | 25–27% smaller gzipped Wasm than Rust; explicit 1 MiB stack; SIMD128 + bulk memory; zero panic/format bloat. | Enforce explicit Wasm stack sizing and zero-bloat freestanding emit in Home's Wasm backend. |
| 22 | **Systems Stdlib Defaults** | `SecureMap` (SipHash), `DirFd`, `write_atomic`, `SyncMode`, `Uring` + `Poll`, `caps_snapshot()`, zero-copy `std.bytes`. | Adopt `SecureMap`, `DirFd`, `write_atomic`, `caps_snapshot()`, and zero-copy byte reader idioms. |
| 23 | **Toolchain & Migrations** | `toolchain use/install/list/default`, `update`, declarative `rewrite --to X.Y.Z` migrations. | Add project toolchain pinning and declarative `.home` migration rewrites pre-1.0. |
| 24 | **CI Ratchets & Diff-Fuzz** | Monotonic TSV ratchets (`std-silent-clone`, `symbol`, `folder-shape`), `diff-fuzz`, `bconform`, `INVARIANTS.md`. | Add `docs/docs/INVARIANTS.md`, differential fuzzing (`RFC 0002` Phase 3), and monotonic baseline ratchets. |

---

## 2. Explicit Non-Goals

Home intentionally **does not** adopt the following Blood choices:

1. **No `import` statements**: Home preserves explicit `import` / `export` (`D004`).
2. **Mutable-by-default `let`**: Home preserves immutable-by-default `let` and explicit `let mut`.
3. **Mandatory LLVM/Clang external toolchain**: Home preserves its zero-dependency direct native & freestanding `--kernel` codegen (`D008`).
4. **Banning `dyn` traits, associated types, stored capturing closures, and operator overloading**: Home retains full closures/traits/operators while adopting zero-alloc non-escaping closure fast paths.
5. **Second error runtime (`fails { E }` separate from `Result<T, E>`)**: Home preserves `Result<T, E>` (`D003`) and adds `errdefer`, `catch` ergonomics, and Pickier `home/silent-catch` linting.
6. **Sprawling unaudited monorepo packages**: Core compiler/runtime/stdlib stability comes first; capability-sandboxed external packages scale the ecosystem.
7. **Premature compiler self-hosting**: Keep Zig as the shared compiler/runtime host through 1.0.
8. **Duplicate standalone lint/format infrastructure**: All linting converges on `pickier` (`D018`).

---

## 3. Six Implementation Tracks

1. **Track 1 (P0)**: RFC 0003, `INVARIANTS.md`, `skills/home/SKILL.md`, `NativeAllocator` debug modes (`HOME_RT_SCRUB`, `HOME_RT_NOCACHE`, `HOME_RT_GUARD`), Pickier unified linting + `.home` semantic rules (`--dead`, `silent-catch`, `assertless-test`, etc., overlay-verified `--fix`), and DX CLI (`home map`, `home show`, `home guide`, `--self-profile`, `--json`, `HOME_CALLS`).
2. **Track 2 (P0/P1)**: Refinement types (`type Name = Base where expr`), `@budget`, `@overflow(wrap|trap)`, interleaved `requires`/`ensures`, fail-closed `VerifiedUnit` certificate gate, and standalone zero-search witness replay oracle.
3. **Track 3 (P1)**: `errdefer`, `linear` must-consume types, `view T` & per-field mutation summaries in `packages/safety/src/borrow_checker.zig`, `SlotMap<T>`, `NonZero`/`NonMax` niche types.
4. **Track 4 (P1)**: Static `needs`/`provide` capability system (`service`/`layer`) and Pantry/manifest `caps`, `allow_ffi`, `allow_callbacks`, and transitive `Grant` sandboxing.
5. **Track 5 (P1/P2)**: External pruned cache (`~/.cache/home`, `home cache prune`), `Tape` property shrinking + `hm1_` replay tokens, deterministic `SimClock`/`SimFs`/`SimNet`, `verify` model checker (`Model`, `Proof`, `ReachTracker`), event-driven `TaskScope.raceAll`.
6. **Track 6 (P2)**: `@derive(SoA)` & sandboxed `@deriver`, `std.hot` generational handle table, `home bench` & `home profile --save/--compare`, `--emit-header`, and CI ratchets.

---

## 4. Wave 2 Deep-Dive Additions (32 Additional High-Leverage Improvements)

A deeper audit of Blood's runtime (`std/rt`), diagnostics (`compiler/diag`), emitter (`compiler/emit`), test runner (`compiler/runner`), `std/`, `pkg/`, and verification harnesses (`apps/bdev`, `tools/bconform`, `tools/diff-fuzz`) adds five concrete Wave 2 implementation groups:

| Group | Wave 2 Additions | Target Home Owners |
|---|---|---|
| **W2.1 Runtime Reliability & OS** | Opt-in lock-order inversion detector (`HOME_RT_LOCKDEP=1\|strict`), async-signal-safe `SIGTERM` latch (`sigterm_latch`), adaptive zero-idle-CPU scheduler monitor (`Clotmon`), threadless indexed 4-ary `TimerHeap`, tri-state OS capability probing (`Caps`: `Yes`/`No`/`Denied`). | `packages/threading/`, `packages/signal/`, `packages/async/`, `packages/platform/` |
| **W2.2 Diagnostics, Perf & Codegen** | Compiler perf alarms (`HOME_PERF_WARN=1`), deduplicated causal borrow/move notes, Scalpel 4-tier color depth (`Mono`/`C16`/`C256`/`Truecolor`) + `NO_COLOR`/`FORCE_COLOR` policy, terminal escape-sequence hazard sanitizer, contiguous 4/8-byte LE load merge (`byte_load_opt`), tamper-evident `OutputReceipt` link proof, static transitive heap-budget audit (`HOME_BUDGET_AUDIT`). | `packages/diagnostics/`, `packages/optimizer/`, `packages/cache/`, `packages/types/` |
| **W2.3 Testing, Fuzzing & Bench** | ASCII RS/US framed test expect markers (`\x1eHOME_EXPECT_V2\x1f`), checkout-token `Gen` capability over `Tape` with `sometimes` coverage, interleaved ABBA statistical `strobe` benchmark runner with stdout checksum guard, cross-backend `diff-fuzz` program generator & `ddmin` shrinker. | `packages/testing/`, `packages/profiler/`, `packages/fuzz/` |
| **W2.4 Data Structures & Security** | Hybrid dense-bitset / sparse-set `Worklist` & `IdSet` (`DenseSparse`), zero-copy streaming RFC 8259 `JsonFramer`, secret-safe `Redacted<T>` + accumulated layered config, comment-preserving CST TOML editor, probabilistic sketches (`BloomFilter`, `CountMinSketch`, `HyperLogLog`), non-page-crossing SIMD `loadTail`. | `packages/collections/`, `packages/json/`, `packages/config/`, `packages/toml/` |
| **W2.5 Agent MCP, Migrations & CI** | Built-in `home mcp` JSON-RPC server (`home_map`, `home_show`, `home_guide`, `home_lint`), declarative `home rewrite` migration engine, deterministic SwiftPM C-ABI bridge generator (`home-swift`), monotonic CI TSV ratchet verifier, universal black-box CLI contract checker (`bconform` contract suite), and hermetic release artifact & `UPGRADE.md` validator. | `src/`, `packages/ffi/`, `scripts/`, `tools/ratchets/` |
