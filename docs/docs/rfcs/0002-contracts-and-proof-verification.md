---
description: "RFC 0002 capturing architectural lessons from Anthropic's Rattle (contracts, proof obligations, small TCB, verified lowering, and AI-assisted verification loops) and proposing a phased contract and proof-verification roadmap for Home."
---

# RFC 0002: Contracts, Proof Obligations, and Verified Compilation (Lessons from Rattle)

- **Status**: Draft RFC
- **Date**: 2026-12-22
- **Related**:
  - [Home Sound TypeScript Mode (`home.sound`)](../SOUND_MODE.md)
  - [RFC 0001: Machine Number Types and Fixed-Layout Structs](./0001-sound-machine-types.md)
  - [Compiler Pipeline](../COMPILER_PIPELINE.md)
  - [Home Technical Decisions](../DECISIONS.md) (`D001`, `D006`, `D007`, `D008`, `D010`, `D017`)
  - [Pinned Corpus Verification Reconciliation Ledger](../VERIFICATION_RECONCILIATION.md)
  - External reference: [Anthropic Rattle (`anthropics/rattle`)](https://github.com/anthropics/rattle)

## Motivation & Current Baseline in Home

As AI coding agents generate a growing fraction of systems, runtime, and application code, testing alone cannot cheaply rule out memory errors, integer overflows, out-of-bounds accesses, or broken invariants across large codebases. Formal contracts and machine-checked proofs invert the review bottleneck: humans and CI audit **specifications and explicit assumptions**, while the compiler or proof checker verifies that implementations satisfy them.

Home already has several foundations in place that make contract-driven verification a natural progression rather than a greenfield rewrite:

| Layer | What Already Exists in `home-lang/home` | Current Gap |
| --- | --- | --- |
| **Contract syntax (`.home`)** | `packages/lexer/src/token.zig` defines `.Requires` and `.Ensures`; `packages/ast/src/ast.zig` defines `ContractClause`, `FnDecl.requires_clauses`, and `FnDecl.ensures_clauses`; `packages/parser/src/parser.zig` parses `requires expr [, "msg"]` and `ensures [\|result\|] expr [, "msg"]`. | No downstream pass (`packages/types`, `packages/safety`, `packages/interpreter`, `packages/optimizer`, `packages/codegen`) consumes `requires_clauses` or `ensures_clauses` yet. The parser currently requires all `requires` clauses to precede `ensures` clauses. |
| **Unsafe & borrow safety** | `packages/types/src/type_system.zig` enforces `unsafe fn`, `extern fn`, and raw-pointer boundaries; `packages/safety/src/borrow_checker.zig` implements ownership and borrow checks (`D001`, `D010`). | No machine-readable manifest of unproved `unsafe`/`extern` assumptions; borrow checker is trusted directly rather than checked independently. |
| **Sound TypeScript & machine types** | `home.sound` (`HM9001`–`HM9009`, [SOUND_MODE.md](../SOUND_MODE.md)) closes TS unsoundness holes; [RFC 0001](./0001-sound-machine-types.md) defines `i8`–`u64`/`f32`/`f64`, `Struct<T>`, and `DenseArray<T>` backed by SoA HIR (`packages/hir/src/hir.zig`) and SSA AOT IR (`packages/ts_aot/src/ir.zig`, `D017`). | No contract annotations or static obligation discharge to elide bounds, null, or `D006` overflow checks in `packages/ts_aot` or `packages/codegen`. |
| **Execution & codegen** | Direct native backends (`D008`): `NativeCodegen` (x86-64), `Aarch64NativeCodegen`, `HomeKernelCodegen`, plus `packages/interpreter` and `packages/ts_aot`. | No automated differential verification suite continuously comparing interpreter vs. native codegen / AOT semantics. |

This RFC distills what Home should—and should not—adopt from Anthropic's open-source **Rattle** research preview (`anthropics/rattle`) and maps those lessons onto Home's actual compiler pipeline.

---

## 1. Reference Study: Anthropic's Rattle (`anthropics/rattle`)

Rattle (Apache 2.0 research preview, December 2026) demonstrates an end-to-end architecture for AI-authored, formally verified systems code built from three components:

1. **`rattle/` (Language, Compiler & Program Logic)**:
   - A Rust-like systems language where functions carry `requires` and `ensures` contracts (plus `#[total]` termination markers).
   - Example from Rattle's `Vec::at`: the caller proves `index < length self.now`, allowing the implementation to omit the runtime bounds check without sacrificing memory safety.
   - Contracts are lifted into proof obligations over MIR; routine obligations are discharged automatically from the borrow checker or decision procedures (`omega`, `grind`, `simp`), while harder goals are closed by handwritten or AI-authored proofs.
   - Supports an opt-in `#![dialect(Rust)]` mode so unannotated code can start with automatic memory-safety proofs and tighten contracts gradually.
   - Ships a self-hosted O3 backend with a refinement theorem (`IsCompiledFrom`) carrying MIR-level guarantees down to x86-64 Linux machine bytes, alongside fast `--unproved` / `--incremental` debug builds targeting `<100ms` edit-to-binary turnaround.
2. **`antt/` (Proof Assistant & Checker)**:
   - A predicative Cartesian cubical type-theory proof assistant written in Rust, specifically tuned for AI-agent workflows: fast parallel checking, opaque-by-default definitions (requiring explicit `unfolding` / `abbrev`), proof terms instead of opaque tactic scripts, structured open-goal inspection (`antt check --allow-holes`, `antt info`), and a small standalone rechecker (`antt-core`) with a separate minimal kernel.
   - Scaled to checking 230,000+ translated Mathlib theorems.
3. **`x86-model/` (Formal Machine & OS Model)**:
   - Executable formal semantics of x86-64-v3 (x86-TSO memory model) and Linux user-space processes (`UserMachine`) in Lean and AnTT, validated via hardware fuzzing and red-teaming (capable of booting Linux and running nginx/CPython/Doom on the model).
4. **In-Repo Agent Skills (`skills/rattle`, `skills/antt`)**:
   - Concise operational guides teaching coding agents the exact iterative proof loop, fast targeted checks (`bazel run //PKG:NAME.dev -- --only PREFIX`), and strict anti-gaming rules.

### Critical Caveats from `rattle/docs/THREAT_MODEL.md`

Rattle's own threat model is unusually candid and directly informs what Home must guard against:

- **Unmaintained, unaudited research preview**: Rattle explicitly warns that it is not security-audited, not maintained, and not ready for production or untrusted code. Home must learn from its architecture rather than depending on Rattle or AnTT directly.
- **Trusted Computing Base (TCB) still includes the frontend & kernel**: Proofs describe **MIR**, not surface syntax. Rattle documents that frontend lowering bugs can silently verify a different program than the source a human reads. Its AnTT kernel, elaborator, cache, driver, and x86/Linux model are also in the TCB.
- **Foreign code becomes axioms**: Every FFI contract is an unproved axiom written to `NAME.verdict.axioms`; a single false FFI contract voids memory safety for the entire program.
- **Stale caches broke soundness**: AnTT previously accepted false statements due to stale cache artifacts after axiom or library changes; authoritative verdicts require clean or content-validated checks (`--no-cache`).
- **Misleading contracts**: Surface syntax hazards (e.g., an uppercase pattern variable `Some LIMIT` silently binding a fresh variable instead of matching constant `LIMIT`) can make a contract vacuous without error.
- **Resource exhaustion caveat**: Stack overflow or OOM can abort at any call, so a verified contract still requires running the binary to confirm progress.
- **AI red-team audit results**: Adversarial AI audits found **zero** miscompilations in the pure verified backend, but found **dozens** of bugs in the frontend, foreign-code boundaries, and contracts. This validates prioritizing frontend clarity, FFI auditing, and differential testing early.

---

## 2. Architectural Principles for Home

Home should adopt six concrete engineering principles from Rattle while staying faithful to Home's Zig-speed / Rust-safety / TypeScript-ergonomics goals:

### 2.1 Opaque Function Contracts & Proof-Driven Check Elimination
Callers should depend strictly on a callee's signature and `requires` / `ensures` contracts—never on its body. This enables modular, incremental verification (editing a body without re-checking callers) and turns verified preconditions into safe optimization facts: when a caller proves `index < buf.len` or `divisor != 0`, `packages/optimizer`, `packages/codegen`, and `packages/ts_aot` can elide redundant bounds, null, division, and `D006` integer-overflow checks with zero semantic loss.

### 2.2 Untrusted Generators, Small Trusted Checker
Rattle's borrow checker and proof generator are **not trusted** because a small independent checker validates their output. Home should adopt this separation as verification matures: keep complex inference, borrow heuristics (`D010`), and solver/tactic search out of the TCB by having them emit checkable obligations or certificates verified by a compact, auditable checker.

### 2.3 Explicit Axiom & Escape-Hatch Ledger (`*.verdict.axioms`)
Every unproved assumption in a verified build must be loud and inspectable:
- `unsafe fn` and `unsafe` blocks
- `extern fn` / C FFI declarations and their assumed contracts
- `home.sound` escape hatches (`HM9001`–`HM9009` suppressions, `validate<T>` boundaries, unmodeled-any fallbacks)
- Unproved modules or `--unproved` dev builds

A verified build should print and emit a machine-readable `*.verdict.axioms` manifest so reviewers and CI only need to audit contracts and axioms.

### 2.4 Gradual Opt-In Without Ceremony
Just as Rattle preserves `#![dialect(Rust)]` and Home preserves standard `tsc` compatibility outside `home.sound`, contracts and proof checking must remain **opt-in**:
- Unannotated `.home` programs keep today's low-ceremony ergonomics.
- Annotated functions get runtime checking in debug builds and static discharge where provable.
- Opt-in verified modules / `home.sound` builds enforce complete discharge and zero silent escape hatches.

### 2.5 IR-Boundary Semantics & Differential Verification First
Before investing in machine-code formalization, Home should lock down unambiguous semantics at its IR boundary (`D007`, `packages/ts_aot/src/ir.zig`, and a unified SSA MIR for `.home`) and run continuous differential testing across `packages/interpreter`, `packages/codegen` (`NativeCodegen` / `Aarch64NativeCodegen`), and `packages/ts_aot`. Rattle's own red-team results prove that frontend/lowering bugs dominate long before backend proofs pay off.

### 2.6 AI-Agent Verification Loop & Anti-Gaming Discipline
Verification tools succeed when agents can iterate rapidly and honestly:
- **Fast dev loop**: Support fast incremental / `--unproved` iteration (`<100ms` target for small edits), while clearly labeling unproved and incremental runs as **non-verdicts**.
- **Targeted checking**: Support per-function / prefix filtering (e.g., `home verify --only <prefix>`) with structured open-goal output naming each goal, available local facts, and source spans.
- **Strict anti-gaming policy**: Agents must never manufacture a green build by weakening an `ensures` clause, strengthening a `requires` clause on a public API, adding `unsafe`/FFI axioms, disabling `home.sound`, or skipping checks unless explicitly requested. Unprovable obligations must be reported as open goals with their exact blocker.

---

## 3. Proposed Contract Surface & Semantics

### 3.1 Native `.home` Surface (Building on Existing Parser Support)

Home already lexes and parses `requires` and `ensures` clauses on `FnDecl` (`packages/parser/src/parser.zig:1557-1644`). RFC 0002 formalizes and extends that surface using idiomatic `.home` syntax:

```home
fn get_unchecked(items: []u32, index: usize): u32
  requires index < items.len, "index must be in bounds"
  ensures |result| result == items[index]
{
  return items[index] // bounds check eligible for static elimination
}

fn clamp(x: i32, lo: i32, hi: i32): i32
  requires lo <= hi
  ensures |result| result >= lo && result <= hi
{
  if (x < lo) {
    return lo
  }
  if (x > hi) {
    return hi
  }
  return x
}
```

**Planned surface refinements over the existing parser**:
1. **Order-independent clauses**: Allow multiple `requires` and `ensures` clauses in any order on a function signature (removing the current `requires`-before-`ensures` parser constraint).
2. **Pure contract subset**: Contract expressions must be statically pure—no heap/state mutation, no IO, no `unsafe` calls, no panics, and no calls to impure functions. Contracts never have observable side effects if elided after static proof.
3. **Avoid misleading contract patterns**: Reject unbound identifier patterns inside contract clauses that shadow constants or enum variants (directly preventing Rattle's documented `Some LIMIT` vacuous-contract trap).
4. **Loop invariants & termination (Phase 2+)**: Add optional `invariant <expr>` and `decreases <expr>` clauses on `while` / `for` loops, `old(expr)` for postconditions referencing pre-state of `mut` parameters, and `@total` for functions guaranteed to terminate without panicking.
5. **Separated specs & proofs (Phase 3+)**: When external/machine-checked proofs are added, keep specifications (`specs/`) separate from proofs (`proofs/`) so specifications cannot import proof internals and reviewers only read contracts + `specs/`.

### 3.2 `home.sound` TypeScript Surface (Zero Parser Breakage)

Following [RFC 0001](./0001-sound-machine-types.md), TypeScript contracts must stay 100% compatible with standard `tsc`, formatters, and TC39 type-stripping engines. Initial support should use JSDoc contract tags (or erasable `home:contracts` helpers) checked under `home.sound`:

```ts
import type { DenseArray, i32 } from "home:types";

/**
 * @requires index >= 0 && index < buf.length
 * @ensures result >= 0
 */
function sumPrefix(buf: DenseArray<i32>, index: i32): i32 {
  // Under `home.sound` + `packages/ts_aot`, discharged bounds and overflow
  // obligations eliminate redundant checks in native codegen.
  let acc: i32 = i32(0);
  for (let i: i32 = i32(0); i < index; i = i32(i + 1)) {
    acc = i32(acc + buf[i]);
  }
  return acc;
}
```

When `home.sound` is disabled, contract tags have zero effect on standard TypeScript conformance.

---

## 4. Trusted Computing Base (TCB), Caching & Soundness Hygiene

### 4.1 Explicit TCB by Verification Tier

Home must always state honestly what a build actually checks versus trusts:

| Tier | What Is Checked | What Remains in the TCB | Honest Claim |
| --- | --- | --- | --- |
| **Tier 0: Unproved / Default** | Standard type checking + borrow checking (where enabled) | Full compiler, runtime, FFI | No formal contract guarantee. |
| **Tier 1: Checked Contracts (Phase 1)** | Contract well-typedness, purity, debug runtime assertions, `*.verdict.axioms` inventory | Lexer, parser, type checker, interpreter/codegen, runtime, FFI | Contracts are type-checked and enforced dynamically in debug; all `unsafe`/`extern` assumptions are inventoried. |
| **Tier 2: Static Discharge & Certified Checks (Phases 2–3)** | Static discharge of bounds/null/overflow/contract obligations; standalone certificate checker verifies discharged obligations | Frontend AST→IR lowering, certificate checker kernel, codegen (mitigated by differential fuzzing), FFI axioms | Discharged obligations hold at IR level under listed axioms; elided checks are justified by checked obligations. |
| **Tier 3: Verified Lowering (Phase 4 Horizon)** | Refinement proof from formalized SSA IR to machine code for selected verified targets/subsystems | Frontend→IR lowering, external proof kernel, formal ISA/OS model, FFI axioms | End-to-end semantic preservation from IR to machine bytes under documented machine assumptions. |

### 4.2 Cache & Verdict Hygiene

Directly addressing AnTT's documented stale-cache soundness faults:
- **Incremental caches are for development speed only**: Cached incremental checks (`--incremental`, `.dev` loops) must never emit a final verification verdict.
- **Content-addressed clean verdicts**: Authoritative verification verdicts (`home verify` / CI gates) must hash all transitive source files, compiler/checker version, target triple, and enabled axiom flags, and support `--no-cache` full rechecks.
- **No silent downgrade**: If a crate or dependency contains unproved modules, `unsafe` blocks, or `extern fn` declarations, the verdict output must list them explicitly rather than printing a silent success.
- **No unwired claims (`D008`, [VERIFICATION_RECONCILIATION.md](../VERIFICATION_RECONCILIATION.md))**: Never advertise a contract check, solver pass, or verification tier as active until it is wired into `build.zig`, exercised by CLI regression tests, and backed by runtime/verification evidence.

---

## 5. Phased Implementation Roadmap

### Phase 1: Wire Existing `.home` Contracts + Axiom Manifest
- **Parser (`packages/parser/src/parser.zig`)**: Allow interleaved `requires` / `ensures` clauses and preserve accurate source spans on `ast.ContractClause`.
- **Type & purity checking (`packages/types/src/type_system.zig`)**: Type-check `requires_clauses` and `ensures_clauses` as `bool`, bind `|result|` to the function's return type in `ensures`, and reject impure expressions inside contracts.
- **Dynamic enforcement (`packages/interpreter`, `packages/codegen`)**: Lower `requires` to entry checks and `ensures` to return-path checks in interpreter and debug builds, reporting the clause's message and source span on failure.
- **Axiom ledger (`src/main.zig`, `packages/types`)**: Add `--emit-axioms` producing `*.verdict.axioms` enumerating every `unsafe fn`, `unsafe` block, `extern fn`, and unproved contract in the compiled module graph.

### Phase 2: Static Obligation Discharge & Proof-Driven Check Elimination
- **Fact propagation & solver (`packages/optimizer`, `packages/ts_aot/src/opt.zig`, `packages/safety`)**: Implement a lightweight intra-procedural interval, non-null, and linear-arithmetic (`omega`-style) solver over CFG/SSA to discharge routine `requires`, slice bounds, nullability, and `D006` overflow obligations.
- **Check elimination (`packages/codegen`, `packages/ts_aot`)**: Feed statically discharged facts into `NativeCodegen`, `Aarch64NativeCodegen`, `HomeKernelCodegen`, and `packages/ts_aot` to eliminate proven-redundant bounds and overflow branches (pairing directly with RFC 0001's `DenseArray<T>` and machine numeric types).
- **Agent-friendly CLI (`home verify`)**: Add targeted `--only <prefix>` verification and structured open-goal diagnostics (`HM91xx` range) printing each open obligation, its source span, and the local facts in scope.

### Phase 3: Differential Verification, Certificate Checking & Agent Skills
- **Differential fuzzing (`packages/fuzz`, `packages/interpreter`, `packages/codegen`, `packages/ts_aot`)**: Continuously fuzz randomized `.home` and `home.sound` TS programs across interpreter, x86-64 codegen, AArch64 codegen, and JS runtime to catch frontend and lowering miscompilations early.
- **Small independent checker**: Emit compact checkable certificates for borrow checks and discharged arithmetic/contract obligations so a small standalone verifier can validate results without trusting the full optimizer or borrow checker.
- **In-repo agent skills**: Publish concise skills documenting Home's contract syntax, `home.sound` rules, `home verify --only` loop, and anti-gaming rules for coding agents working in Home repositories.

### Phase 4: Verified Lowering & Machine-Model Bridge (Research Horizon)
- **Formalized SSA IR semantics**: Define executable reference semantics for Home's unified SSA IR (`D007`, `packages/ts_aot/src/ir.zig`, and future `.home` SSA MIR) so optimizations and lowering passes can be tested and eventually proved semantics-preserving.
- **Targeted high-assurance subsystems**: Evaluate exporting obligations for critical low-level components (`HomeKernelCodegen`, allocator invariants, crypto/FFI wrappers) to an established proof assistant (such as Lean 4) or SMT backend—reusing mature proof infrastructure rather than building a custom proof assistant from scratch, while preserving `D008`'s single direct native codegen stack.

---

## 6. Explicit Non-Goals

- **No bespoke cubical theorem prover**: Home will not build or maintain its own AnTT-equivalent dependent type theory before Phases 1–3 prove sustained value.
- **No regression in default ergonomics**: Unannotated `.home` code and default TypeScript compilation remain fast and ceremony-free.
- **No unwired speculative backends**: Consistent with `D008`, verification must strengthen Home's real `packages/codegen` and `packages/ts_aot` pipelines rather than introducing disconnected parallel compilers.
- **No conflation of dev speed with verdicts**: `--unproved` and cached incremental builds exist for `<100ms`-class iteration and must never be reported as verified builds.

---

## 7. References

- Anthropic Rattle repository overview: `anthropics/rattle` (`README.md`, `rattle/README.md`, `rattle/docs/GUIDE.md`)
- Rattle threat model & TCB audit: `anthropics/rattle` (`rattle/docs/THREAT_MODEL.md`, `rattle/compiler/backend/refinement/README.md`)
- AnTT checker & agent workflow skills: `anthropics/rattle` (`antt/docs/overview.md`, `skills/rattle/SKILL.md`, `skills/antt/SKILL.md`)
- Formal x86-64 / Linux model: `anthropics/rattle` (`x86-model/README.md`)
- Home existing foundations:
  - `packages/lexer/src/token.zig`, `packages/ast/src/ast.zig`, `packages/parser/src/parser.zig` (existing `requires` / `ensures` contract AST & parser)
  - `packages/types/src/type_system.zig`, `packages/safety/src/borrow_checker.zig` (unsafe boundaries & borrow checker)
  - `docs/docs/SOUND_MODE.md`, `docs/docs/rfcs/0001-sound-machine-types.md`, `docs/docs/DECISIONS.md`
