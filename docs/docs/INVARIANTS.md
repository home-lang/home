---
description: "Normative architecture invariants, canonical package owners, cache-key soundness rules, and PR review checklist for Home."
---

# Home Architecture Invariants

> Status: normative. Enforce rules with types, Pickier lints, unit tests, and CI ratchets first; use this document to locate canonical owners and guide design review.

## Core Invariants

1. **Single canonical owner — never duplicate.** Do not mirror or stack workarounds around another package's lexer, parser, resolver, type checker, borrow checker, verifier, or linter. Fix the root owner or report the gap.
2. **Honest verification boundaries (`RFC 0002`, `VERIFICATION_RECONCILIATION.md`).** Never advertise a pass, check, or CLI flag as active until it is wired into `build.zig`, exercised by tests, and backed by reproducible evidence. Incremental caches and `--unproved` runs are dev loops, never authoritative verification verdicts.
3. **Cache-key soundness.** Every persistent or shared compiler cache key must use full 256-bit digests (never truncated), explicit length framing and variant tags (never raw concatenation; optional fields must emit an explicit absent tag), order-honest serialization, and `stat`-free inputs (`mtime`/`size` are local accelerators only, never shared key inputs). Exclude zero-digest sentinels and store-local ordinals.
4. **No untracked bypass knobs.** Environment variables that alter compilation, verification, runtime allocator safety, or caching must be documented in the tracked env-var ledger below and must never silently disable soundness checks.
5. **Unified linting via Pickier (`D018`).** Do not add standalone regex linters in scripts or duplicate reporting/directive/config machinery in `packages/linter/`. Route lint checks through the Pickier-backed lint pipeline.
6. **Bounded host resource discipline.** All test runners and build harnesses must reap entire process groups on exit/timeout and respect host concurrency limits (`-j1`/`-j2` on 18 GB hosts).

## Canonical Package Owners

| Concern | Canonical Owner | Primary Entry Points |
|---|---|---|
| `.home` lexing & tokens | `packages/lexer/` | `Lexer.tokenize`, `TokenType` |
| `.home` AST | `packages/ast/` | `ast.Program`, `FnDecl`, `ContractClause` |
| `.home` parsing & module resolution | `packages/parser/` | `Parser.parse`, `module_resolver.zig` |
| `.home` type checking & inference | `packages/types/` | `TypeChecker.check`, `type_system.zig` |
| Contracts, prover & axioms | `packages/types/` | `contract_verifier.zig`, `axioms.zig`, `VerifiedUnit` |
| Ownership & borrow checking | `packages/safety/`, `packages/types/` | `borrow_checker.zig`, `ownership.zig`, `drop_safety.zig` |
| Capabilities & effects | `packages/types/`, `packages/pkg/` | `effect_system.zig`, `capabilities.zig`, manifest policy |
| Native direct codegen & allocator | `packages/codegen/` | `native_codegen.zig`, `aarch64_native_codegen.zig`, `home_kernel_codegen.zig`, `native_allocator.zig` |
| Interpreter | `packages/interpreter/` | `interpreter.zig`, `value.zig` |
| TypeScript compiler & `home.sound` | `packages/ts_*`, `packages/hir/`, `packages/binder/` | `ts_driver`, `ts_checker`, `ts_emit`, `ts_aot` |
| Tracked queries & incremental cache | `packages/query/`, `packages/cache/` | `query.zig` (`Db`, `Slot`), `incremental.zig`, `ir_cache.zig` |
| Linting & formatting | `pickier` (`~/Code/Tools/pickier`) + `packages/linter/` | `src/lint_command.zig`, Pickier native engine, `.home` rule provider |
| Structured concurrency & shared sync | `packages/async/`, `packages/threading/` | `structured.zig`, `shared_struct.zig` |
| Testing, fuzzing & verification | `packages/testing/`, `packages/fuzz/`, `packages/home_test/` | `tape.zig`, `verify.zig`, `fuzz.zig`, `runner.zig` |
| Profiling & metrics | `packages/profiler/` | `cpu_profiler.zig`, `memory_profiler.zig`, `flamegraph.zig` |
| CLI orchestration & DX | `src/main.zig` | `check`, `verify`, `build`, `run`, `test`, `lint`, `map`, `show`, `guide`, `cache` |

## Tracked `HOME_*` Environment Variables

| Variable | Owner | Effect |
|---|---|---|
| `HOME_CACHE_DIR` | `packages/cache/` | Overrides external cache root (defaults to `~/.cache/home` / `$XDG_CACHE_HOME/home`). |
| `HOME_CACHE_MAX_GB` | `packages/cache/` | Auto-prune threshold in GiB (default `10`; `0`/`off` disables). |
| `HOME_RT_SCRUB` | `packages/codegen/src/native_allocator.zig` | `1` fills freed slab blocks with `0xDD` and verifies integrity on reuse. |
| `HOME_RT_NOCACHE` | `packages/codegen/src/native_allocator.zig` | `1` bypasses slab freelists and maps/unmaps every allocation directly. |
| `HOME_RT_GUARD` | `packages/codegen/src/native_allocator.zig` | `1` places an unreadable/unwritable guard page adjacent to each allocation. |
| `HOME_PICKIER_ROOT` | `build.zig` | Overrides path to the `pickier` checkout (`pantry/pickier`, `$HOME/Code/Tools/pickier`). |
| `HOME_ZIG_TLS_ROOT` | `build.zig` | Overrides path to the `zig-tls` checkout (`pantry/zig-tls`, `$HOME/Code/Libraries/zig-tls`). |
| `HOME_RUN_SOUND` | `src/main.zig` | `1` enables `home.sound` (`HM9001`–`HM9009`) by default. |
| `HOME_CALLS` | `src/main.zig` | `1` appends opt-in local CLI timing/command records to `~/.home/calls.jsonl` (never transmitted). |
| `HOME_RT_LOCKDEP` | `packages/threading/src/lockdep.zig` | `1` or `strict` enables runtime lock-order inversion & waker-under-lock detection (`0 B` mapped when off). |
| `HOME_PERF_WARN` | `packages/diagnostics/src/perf_alarms.zig` | `1` emits at most one `perf warning:` to stderr on unexplained compiler wall time or cache bypasses. |
| `HOME_BUDGET_AUDIT` | `packages/types/src/budget_audit.zig` | Enables static transitive call-graph heap-allocation audit for `@budget(max_heap_allocs: 0)` roots. |
| `HOME_TASKS_STATS` | `packages/async/src/clotmon.zig` | Emits zero-alloc `home.tasks.stats.v1` NDJSON scheduler telemetry lines. |
| `NO_COLOR` / `FORCE_COLOR` | `packages/diagnostics/src/terminal_render.zig` | Controls ANSI emission (`no-color.org` precedence). |

## PR Review Checklist

1. **Canonical owner respected?** Extends the owner above instead of duplicating logic or adding a workaround.
2. **Cache-key sound?** Full 256-bit framed/tagged digest, order-honest, `stat`-free, registered with `home cache prune`.
3. **Verification honest?** No weakened `ensures`, no strengthened `requires` to game a pass, no silent `unsafe`/FFI axioms, no unwired claims.
4. **Linting via Pickier?** Runs `bunx --bun pickier .` cleanly and uses Pickier's `Issue`/reporter pipeline rather than custom ad-hoc linters.
5. **Bounded tests pass?** Exercised via bounded `-j1`/`-j2` builds and targeted tests with zero orphaned child processes.
