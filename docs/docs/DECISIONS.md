---
description: "Architectural and language design decision log for Home, recording context, alternatives considered, and rationale."
---

# Home Technical Decisions

Track architectural and design decisions to maintain consistency and provide historical context.

**Format**: Each decision includes context, options considered, chosen approach, and rationale.

---

## Language Design

### D001: Borrow Annotations - Implicit vs Explicit

**Status**: ✅**Decided**: Hybrid (Option C)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Context**:
Home aims for "safety without ceremony." Need to decide how much borrowing syntax users must write.

**Options**:

**A) Fully Explicit (Rust-style)**:
```home
fn process(data: &string): usize {  // & required
  return data.len()
}

fn modify(data: &mut string) {  // &mut required
  data.push("!")
}
```
*Pros*: Clear intent, familiar to Rust devs  
*Cons*: Verbose, ceremony

**B) Fully Implicit (Inferred)**:
```home
fn process(data: string): usize {  // compiler infers &string
  return data.len()
}

fn modify(data: mut string) {  // compiler infers &mut string
  data.push("!")
}
```
*Pros*: Clean syntax, less ceremony  
*Cons*: Less obvious, harder to reason about ownership

**C) Hybrid (Default implicit, explicit override)**:
```home
// Implicit by default
fn process(data: string) {  // inferred: &string
  print(data)
}

// Explicit when taking ownership
fn consume(data: own string) {  // explicit ownership
  // data is moved
}

// Explicit mutable borrow
fn modify(data: mut string) {  // inferred: &mut string
  data.push("!")
}
```
*Pros*: Best of both worlds  
*Cons*: Need to learn inference rules

**Chosen**:**Option C (Hybrid)**  

**Rationale**: Reduces ceremony for common cases while allowing explicit control. Most functions don't need ownership, so default to borrowing.

**Implementation**:

- Compiler infers `&T` when function doesn't move
- `own T` keyword for explicit ownership transfer
- `mut` implies `&mut T` for parameters
- Escape analysis determines stack vs heap

---

### D002: Generic Syntax

**Status**: ✅**Decided**: Parentheses (Option B)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Context**:
Need consistent syntax for generic types that's familiar but distinct.

**Options**:

**A) Angle Brackets (Rust/TypeScript/C++)**:
```home
fn identity<T>(value: T): T { value }
let list: Vec<int> = Vec.new()
let map: Map<string, User> = Map.new()
```
*Pros*: Familiar to most developers  
*Cons*: Parsing complexity (>> vs >), visual noise

**B) Parentheses (Zig-style)**:
```home
fn identity(comptime T: type)(value: T): T { value }
let list: Vec(int) = Vec.new()
let map: Map(string, User) = Map.new()
```
*Pros*: Easier parsing, consistent with function calls  
*Cons*: Less familiar, function syntax verbose

**C) Square Brackets**:
```home
fn identity[T](value: T): T { value }
let list: Vec[int] = Vec.new()
let map: Map[string, User] = Map.new()
```
*Pros*: Easy parsing, distinct from expressions  
*Cons*: Conflicts with array syntax

**D) Hybrid (Square for types, parens for bounds)**:
```home
fn identity[T](value: T): T { value }
fn bounded[T: Trait](value: T): T { value }
let list: Vec[int] = Vec.new()
```
*Pros*: Clear separation, no parsing ambiguity  
*Cons*: Two syntaxes to learn

**Chosen**:**Option B (Parentheses)**  

**Rationale**: Easier parsing, no `>>` issues, consistent with function calls. Zig-style syntax familiar to systems programmers.

**Implementation**:
```home
fn identity(comptime T: type)(value: T): T { value }
let list: Vec(int) = Vec.new()
let map: Map(string, User) = Map.new()
```

---

### D003: Error Handling - Result Type Signature

**Status**: ✅**Decided**: Default Error Type (Option B)  
**Priority**: MEDIUM  
**Decided**: 2025-10-21

**Context**:
Need to decide Result type API and default error type.

**Options**:

**A) Explicit Error Type (Rust-style)**:
```home
fn read*file(path: string): Result<string, IOError> {
  // ...
}
```
*Pros*: Type-safe, explicit  
*Cons*: Verbose for simple cases

**B) Default Error Type**:
```home
fn read*file(path: string): Result<string> {  // Error type implicit
  // returns Result<string, Error>
}
```
*Pros*: Cleaner for common case  
*Cons*: Less type safety, hidden type

**C) Multiple Return Values (Go-style)**:
```home
fn read*file(path: string): (string, error) {
  // ...
}
```
*Pros*: Simple, familiar to Go devs  
*Cons*: No `?` operator, must check manually

**Chosen**:**Option B (Default with override)**  

**Rationale**: Reduce ceremony for typical errors while allowing specificity when needed. Global `Error` trait that custom errors implement.

**Implementation**:
```home
// Default error type
fn read*file(path: string): Result(string) { }

// Explicit when needed
fn parse(input: string): Result(Config, ParseError) { }
```

---

### D004: Module System - File-based vs Explicit

**Status**: ✅**Decided**: Hybrid (Option C)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Context**:
How do modules map to files and how are they imported?

**Options**:

**A) File-based (Rust/TypeScript)**:
```
src/
  main.home
  parser/
    mod.home      # or parser.home
    lexer.home
```
```home
import parser/lexer { Lexer, Token }
```
*Pros*: Simple, predictable  
*Cons*: File structure dictates API

**B) Explicit Modules**:
```home
// lexer.home
module parser.lexer

export struct Lexer { }
```
```home
// main.home
import parser.lexer { Lexer }
```
*Pros*: Flexible, decoupled from filesystem  
*Cons*: More ceremony, can be confusing

**C) Hybrid (File-based with re-exports)**:
```
src/
  main.home
  parser.home   # Re-exports lexer + parser
  parser/
    lexer.home
    parser.home
```
```home
// parser.home
export * from parser/lexer
export * from parser/parser

// main.home
import parser { Lexer, Parser }
```
*Pros*: Control over public API, familiar  
*Cons*: Need to maintain re-exports

**Chosen**:**Option C (Hybrid)**  

**Rationale**: File-based for simplicity with explicit exports for API control. Matches TypeScript/Rust patterns.

**Implementation**:
```home
// parser.home - controls public API
export * from parser/lexer
export * from parser/parser

// main.home
import parser { Lexer, Parser }
```

---

### D005: String Type - UTF-8 or Byte Slice

**Status**: ✅**Decided**: UTF-8 with Unsafe Escape (Option D)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Context**:
Balance between safety, performance, and ergonomics.

**Options**:

**A) UTF-8 Validated**:
```home
let s: string = "Hello"  // Always valid UTF-8
// Invalid UTF-8 rejected at compile time or runtime
```
*Pros*: Safe, prevents encoding bugs  
*Cons*: Performance overhead, validation cost

**B) Byte Slice**:
```home
let s: string = "Hello"  // Just []u8
// No validation, raw bytes
```
*Pros*: Zero-cost, maximum performance  
*Cons*: Unsafe, can have invalid UTF-8

**C) Two Types (Swift/Rust-style)**:
```home
let s: String = "Hello"  // UTF-8 validated, heap allocated
let b: &str = "Hello"    // UTF-8 slice, borrowed
```
*Pros*: Flexibility, performance when needed  
*Cons*: Complexity, two types to learn

**D) UTF-8 with unsafe escape**:
```home
let s: string = "Hello"  // Validated by default
let raw = unsafe { string.from*bytes(bytes) }  // Skip validation
```
*Pros*: Safe by default, fast path available  
*Cons*: Unsafe blocks for performance

**Chosen**:**Option D (UTF-8 + unsafe)**  

**Rationale**: Default to safety and correctness. Provide unsafe path for performance-critical code. Most code doesn't need raw bytes.

**Implementation**:
```home
let s: string = "Hello"  // UTF-8 validated
let raw = unsafe { string.from*bytes(bytes) }  // Skip validation
```

---

### D006: Integer Overflow Behavior

**Status**: ✅**Decided**: Debug Panic + Explicit (Option A+D)  
**Priority**: MEDIUM  
**Decided**: 2025-10-21

**Context**:
What happens when integer arithmetic overflows?

**Options**:

**A) Panic in Debug, Wrap in Release (Rust)**:
```home
let x: u8 = 255
let y = x + 1  // Panics in debug, wraps to 0 in release
```

**B) Always Panic**:
```home
let x: u8 = 255
let y = x + 1  // Always panics
```

**C) Always Wrap**:
```home
let x: u8 = 255
let y = x + 1  // Always wraps to 0
```

**D) Explicit Methods**:
```home
let y = x.wrapping*add(1)  // Explicit wrapping
let y = x.saturating*add(1)  // Saturates at max
let y = x.checked*add(1)  // Returns Result
```

**Chosen**:**Option A + D (Debug panic, release wrap, explicit methods)**  

**Rationale**: Catch bugs in development while maintaining performance in production. Provide explicit methods for different semantics.

**Implementation**:
```home
let y = x + 1              // Panic in debug, wrap in release
let y = x.wrapping*add(1)  // Explicit wrapping
let y = x.saturating*add(1) // Saturating
let y = x.checked*add(1)?  // Returns Result
```

---

## Compiler Architecture

### D007: IR Format - SSA or Register-based

**Status**: ✅**Decided**: SSA  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Chosen**: SSA (Static Single Assignment)

**Rationale**:

- Easier optimization (def-use chains)
- Better for incremental compilation
- Cranelift expects SSA
- Standard in modern compilers

**Implementation**:
```
%0 = load @var*x
%1 = load @var*y
%2 = add i32 %0, %1
ret %2
```

---

### D008: AOT Backend - Direct Codegen vs LLVM vs Both

**Status**: ✅**Decided**: Direct native codegen
**Priority**: HIGH  
**Originally decided**: 2025-10-21
**Superseded**: 2026-09-30

**Context**:

The original Cranelift-primary / LLVM-optional plan was never wired into the
compiler. Home's production build path instead uses its direct x86-64 and
AArch64 emitters, while JavaScript and TypeScript standalone builds use the
JavaScriptCore runtime's standalone builder. Keeping untested textual LLVM IR
generators alongside those paths made the documented architecture differ from
the executable one.

**Options**:

- Direct native codegen for x86-64 and AArch64
- LLVM as the sole AOT backend
- Maintain direct and LLVM backends in parallel

**Chosen**: Direct native codegen for user-space AOT.

**Rationale**:

- It is the only Home AOT path connected to `home build` and exercised by the
  codegen suite.
- Maintaining two lowering stacks would split correctness work across ABIs,
  object formats, ownership, and diagnostics before either one is complete.
- The dormant LLVM generators used obsolete AST and Zig APIs and had no build
  or test integration; retaining them implied capability without verification.
- Dynamic JavaScript and TypeScript execution remains a separate JavaScriptCore
  concern and does not constitute a second Home AOT backend.

**Implementation**:

- `NativeCodegen` is the x86-64 user-space backend (`packages/codegen/src/native_codegen.zig`), adopting `regalloc.LinearScanAllocator` (`packages/codegen/src/regalloc.zig`) for callee-saved GPR allocation and the segregated slab allocator (`__home_heap_alloc`/`__home_heap_free` + `munmap`).
- `Aarch64NativeCodegen` is the AArch64 user-space backend (`packages/codegen/src/aarch64_native_codegen.zig`), emitting signed Mach-O/ELF binaries with dynamic `LC_DYLD_INFO_ONLY` `libSystem` GOT stubs for OS threads (`spawn`/`join`) and heap allocation with ownership drop frees.
- Kernel lowering remains explicit and target-specific (`HomeKernelCodegen`).
- All unwired backend prototypes (`llvm_codegen.zig`, `llvm_backend.zig`, `packages/wasm`, `codegen/src/wasm.zig`, `async_transform.zig`, `type_guided_optimizations.zig`) are retired rather than kept as speculative production surfaces, while `packages/linker`, `packages/build/src/lto.zig`, `packages/build/src/cross_compilation.zig`, and `packages/codegen/src/regalloc.zig` are all build-wired and tested in `build.zig`. A future backend requires a new decision plus build, CLI, and regression-test integration before it is advertised.

---

### D009: Cache Storage - Filesystem vs Database

**Status**: ✅**Decided**: Filesystem (content-addressable)  
**Priority**: MEDIUM  
**Decided**: 2025-10-21

**Chosen**: Content-addressable filesystem cache

**Rationale**:

- Simple, no external dependencies
- Easy to inspect/debug
- Git-like model (familiar)
- Fast enough for typical projects

**Structure**:
```
.home/cache/
  ir/
    ab/cd/abcdef123...  # IR files by hash
  obj/
    12/34/123456...     # Object files
  meta/
    modules.db          # SQLite for metadata
```

---

### D010: Borrow Checker Algorithm

**Status**: ✅**Decided**: Hybrid (Option D)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Context**:
Which algorithm to use for borrow checking?

**Options**:

**A) NLL (Non-Lexical Lifetimes) - Rust 2018**:

- Flow-sensitive analysis
- Precise but complex

**B) Polonius - Next-gen Rust**:

- Datalog-based
- More precise than NLL
- Still experimental

**C) Conservative - Simple Scopes**:

- Lexical scopes only
- Simple but restrictive
- Fast to implement

**D) Hybrid - Conservative with NLL hints**:

- Start conservative
- Add NLL for common patterns
- Progressive enhancement

**Chosen**:**Option D (Hybrid)**  

**Rationale**: Ship conservative checker quickly (Month 5), iterate to NLL precision (Month 8). Avoid premature complexity.

**Implementation Plan**:

- **Phase 1 (Month 5)**: Conservative lexical scopes
- **Phase 2 (Month 8)**: Add NLL for common patterns
- **Phase 3 (Month 12)**: Full NLL precision

---

## Tooling

### D011: LSP - Standalone vs Embedded

**Status**: ✅**Decided**: Both (Option C)  
**Priority**: MEDIUM  
**Decided**: 2025-10-21

**Options**:

**A) Standalone Process**:
```bash
ion lsp    # Separate server process
```
*Pros*: Standard LSP, works with all editors  
*Cons*: Extra process, startup time

**B) Embedded in Daemon**:
```bash
ion daemon start  # Includes LSP
```
*Pros*: Shared cache, zero startup  
*Cons*: Tightly coupled

**C) Both**:
```bash
ion lsp          # Quick standalone
ion daemon lsp   # Via daemon
```
*Pros*: Flexibility  
*Cons*: Maintenance burden

**Chosen**:**Option C (Both)**  

**Rationale**: Maximum flexibility for different editor setups. Daemon provides shared cache, standalone for simplicity.

**Implementation**:
```bash
ion lsp          # Standalone process
ion daemon lsp   # Via daemon (shared cache)
```

> **2026-12-29 Addendum (RFC 0003)**: Blood (`anomalyco/blood` `#9314`) removed its compiler daemon in favor of a fast, store-backed standalone CLI plus standalone `lsp`, avoiding background daemon state drift and socket-lifecycle bugs. Home therefore prioritizes a fast standalone query/store-backed `home` CLI and standalone `home lsp --stdio` rather than building a persistent compiler daemon.

---

### D018: Unified Linting & Formatting via Pickier

**Status**: ✅ **Decided**: Reuse `pickier` (`~/Code/Tools/pickier`, `github.com/pickier/pickier`)
**Priority**: HIGH
**Decided**: 2026-12-29

**Context**:
Home previously maintained a standalone `packages/linter/` for `.home` files while running `bunx --bun pickier` for TypeScript, JavaScript, Markdown, JSON, YAML, STX, and Shell files. Expanding `.home` semantic, performance, test-quality, and cache-key linting (RFC 0003) inside a separate linter would duplicate file walking, ignore matching, disable-directive parsing, config loading, and `stylish`/`compact`/`json` reporting.

**Chosen**: Reuse `pickier` directly as Home's unified lint foundation:

- Wire `pickier`'s zero-dependency native Zig lint engine (`packages/zig/src/native/`) into `build.zig` via `-Dpickier-root` / `HOME_PICKIER_ROOT` / `pantry/pickier` / `$HOME/Code/Tools/pickier` (matching the `zig-tls` dependency convention).
- Route TS/JS/JSX/TSX/STX/MD/JSON/YAML/SH/CSS/lockfile linting through Pickier's native Zig engine (and Pickier's parity-verified TypeScript formatter/fixer for `--format` and TS-only plugins).
- Implement `.home` semantic, performance, test-quality, and whole-graph (`--dead`) lint rules using Pickier's `Issue` model, disable directives, reporters, and overlay-verified `--fix`.

---

## Standard Library

### D012: Async Runtime - Bundled vs Optional

**Status**: ✅**Decided**: Implicit Tree-Shakeable (Option C)  
**Priority**: HIGH  
**Decided**: 2025-10-21

**Options**:

**A) Bundled (Go/JavaScript)**:
```home
// Runtime always available
async fn handler() { }
```
*Pros*: Zero setup, consistent  
*Cons*: Binary size, not needed for all programs

**B) Optional (Rust)**:
```home
import std/runtime { Runtime }

fn main() {
  let rt = Runtime.new()
  rt.block*on(async*main())
}
```
*Pros*: Minimal binaries when not needed  
*Cons*: Setup boilerplate

**C) Implicit but Tree-Shakeable**:
```home
// Runtime linked only if async used
async fn handler() { }  // Pulls in runtime automatically
```
*Pros*: Zero boilerplate, minimal when unused  
*Cons*: Magic linking

**Chosen**:**Option C (Implicit + tree-shakeable)**  

**Rationale**: Best DX. Linker can eliminate runtime if no async functions. Compiler warns if runtime size is large.

**Implementation**:
```home
// Runtime auto-linked only if async used
async fn handler() { }  // Pulls in runtime
fn main() { }           // No async = no runtime overhead
```

---

### D013: Collections - Interface-based vs Concrete

**Status**: ✅**Decided**: Hybrid (Option C)  
**Priority**: MEDIUM  
**Decided**: 2025-10-21

**Options**:

**A) Concrete Types (Zig/Go)**:
```home
let v: Vec<int> = Vec.new()
let m: Map<string, int> = Map.new()
```

**B) Interface-based (Java)**:
```home
let v: List<int> = Vec.new()
let m: Dict<string, int> = HashMap.new()
```

**C) Hybrid (Rust)**:
```home
// Concrete by default
let v: Vec<int> = Vec.new()

// Trait when needed
fn process(items: impl Iterator<int>) { }
```

**Chosen**:**Option C (Hybrid)**  

**Rationale**: Concrete for simplicity, traits for abstraction. Most code doesn't need interface indirection.

**Implementation**:
```home
// Concrete by default
let v: Vec(int) = Vec.new()

// Traits when needed
fn process(items: impl Iterator(int)) { }
```

---

### D014: Shared Objects Across JS Workers and Home-Native Threads

**Status**: Decided (Prototype Verified, `#812`)
**Priority**: HIGH
**Decided**: 2026-12-14

**Context**:
JavaScript workers today can share only raw `SharedArrayBuffer` (SAB) byte ranges; structured objects sent via `postMessage` are cloned across realms. Home's runtime needs first-class shared objects that can be accessed concurrently from both JS workers and Home-native OS threads without serialization copies or GC hazards.

**Options**:

**A) Generated SAB-Backed Accessor Classes (from Home Struct Layouts)**:

- Compile Home `Sync` structs (`#806`) into fixed-offset layouts backed by a `SharedArrayBuffer` (or native mmap/aligned allocation exposed as an external SAB).
- Emit thin JS accessor classes (`DataView` + `Atomics.load`/`Atomics.store`/`Atomics.compareExchange` for scalar fields) plus a Home-backed futex/mutex header (`Atomics.wait`/`Atomics.notify` in JS, `std.atomic` + futex in Home).
- *Pros*: Works across both `zig-js` and JSC/Bun without requiring custom GC heap sharing; deterministic layout; zero-copy across JS workers and Home-native threads.
- *Cons*: Variable-length heap fields (strings, dynamic arrays) require an explicit shared-slab allocator or arena handle rather than arbitrary JS objects.

**B) TC39 Shared Structs (`shared struct`, `SharedArray`, `Atomics.Mutex`/`Condition`) Directly in `zig-js`**:

- Implement fixed-layout `SharedStruct` objects directly in Home's `zig-js` runtime (`packages/runtime`), allocated from a non-moving shared heap with atomic field accessors and `Atomics.Mutex`/`Atomics.Condition`.
- *Pros*: Ergonomic JS/TS syntax aligned with TC39 `proposal-structs`; fast inline-cached property access in `zig-js`.
- *Cons*: Not natively understood by prebuilt WebKit/JSC without an external-object bridge; requires a shared non-moving GC or reference-counted shared slab.

**C) Loadable Home Native Modules Exposing `Sync` Handles**:

- Load compiled Home modules from JS (`import { Counter } from "./counter.hm"`), exposing `Sync` structs as opaque handle objects backed by native memory with reference counts and explicit lock/atomic methods.
- *Pros*: Preserves Home's `Send`/`Sync` compile-time safety guarantees (`#806`) and exact native memory ordering (`#807`).
- *Cons*: Crosses FFI boundary on every field access unless paired with Option A's direct SAB layout projection.

**Chosen Direction**: **Hybrid A + B + C (Shared Layout ABI)**

1. **Canonical Shared ABI**: Define a single C/Home-compatible fixed-layout binary representation (`#817`) with an explicit header (magic, layout hash, atomic refcount, futex lock word).
2. **Engine-Agnostic Projection (Option A + C)**: Expose any `Sync` Home struct to JS via a SAB-backed generated accessor view (zero-copy, works identically in JSC and `zig-js`), with `.d.ts` bindings generated by the interop loader (`#786`).
3. **First-Class `zig-js` Fast Path (Option B)**: In `zig-js`, map TC39 `SharedStruct` / `Atomics.Mutex` / `Atomics.Condition` directly onto the same fixed-layout ABI so JS workers and Home-native threads share identical memory without adapters.

**Memory Model & GC Interaction**:

- **JS ↔ Home Ordering**: JS `Atomics.*` operations provide sequentially consistent (`seq_cst`) semantics on `SharedArrayBuffer` elements; Home-native threads access the same words via `seq_cst` (or `acquire`/`release` for mutex-guarded payload fields after acquiring the futex lock word, matching C11/Zig atomics in `#807`). Non-atomic payload reads/writes are permitted only while holding the struct's mutex.
- **No Unmanaged JS Pointers Inside Shared Structs**: Shared structs may contain only machine primitives (`i8`–`i64`, `u8`–`u64`, `f32`, `f64`, `bool`), nested shared structs, fixed-length arrays, and atomic handles to other shared structs — never pointers into a worker's thread-local JS GC heap.
- **Lifetime & GC Pinning**: Each shared allocation carries an atomic reference count. Every JS wrapper (`SharedArrayBuffer` backing store or `SharedStruct` host handle) holds one strong count released by its JS finalizer/backing-store deleter; every Home-native `Arc<Shared<T>>` holds one strong count. The shared memory block is freed only when the atomic count reaches zero, guaranteeing neither JS GC sweeps nor native thread exits can create dangling pointers.

**Prototype Milestone (`#812`, Verified)**:

Implemented in `packages/threading/src/shared_struct.zig` (canonical 16-byte `SharedHeader` + `SharedCounterStruct` with atomic acquire/release mutex word and C ABI thread exports) and verified end-to-end in `tests/shared_struct/shared-struct-prototype.test.ts`: two JS `Worker` threads and one Home-native OS thread concurrently execute 120,000 mutex-guarded mutations on the same `SharedArrayBuffer`-backed struct with zero lost updates (`#802`, `#807`).

---

## Open Questions

Questions that need research before deciding:

### Q001: Can we achieve zero-cost async

**Research Needed**:

- Measure overhead vs hand-rolled state machines
- Compare with Rust's async
- Profile typical async workloads

### Q002: How to handle C interop with borrow checker

**Research Needed**:

- Study Rust's FFI model
- Consider automatic `unsafe` boundaries
- Test with real C libraries

### Q003: WASM target performance expectations

**Research Needed**:

- Benchmark Cranelift WASM output
- Compare with Rust/C WASM
- Identify optimization opportunities

### Q004: Can comptime replace macros entirely

**Research Needed**:

- List all macro use cases (Rust, C++)
- Prototype in comptime
- Identify gaps

---

### D015: Memory Management for AOT-Compiled TypeScript (RC + Escape Analysis vs Tracing GC)

**Status**: Decided: Option B (Escape Analysis + Reference Counting on `NativeAllocator`)
**Priority**: HIGH
**Decided**: 2026-12-14
**Tracking**: #800

**Context**:
AOT-compiled TypeScript (`packages/ts_aot`, see [TS_AOT_SUBSET.md](./TS_AOT_SUBSET.md)) lowers fixed-shape classes, closures, strings, and discriminated unions directly from type-checked HIR to native code without linking JavaScriptCore. We need a memory-management model that keeps standalone binaries tiny, eliminates stop-the-world pauses, interoperates zero-copy with Home-native threads (#805, #812), and remains compatible with hybrid AOT+JIT execution (#815).

**Options**:

**A) Tracing Garbage Collector (Immix / Boehm / Custom Mark-Sweep)**

- *Pros*: Handles arbitrary object reference cycles automatically without `weak` annotations; familiar JS semantics.
- *Cons*: Requires safepoints, stack maps, write barriers, and stop-the-world (or complex concurrent) collection across every native thread; adds runtime binary footprint; complicates zero-copy sharing with Home-native threads and C FFI.

**B) Escape Analysis + Reference Counting (RC) Backed by `NativeAllocator` (#797)**

- *Pros*: Non-escaping objects (short-lived `Vec2`, temporaries, closures) are stack-promoted or deterministically freed at scope exit with zero allocator overhead; escaping objects use a 1-word header (`rc` + flags) allocated from Home's segregated slab `NativeAllocator` (19 ns/op, bounded RSS); deterministic destruction matches `using` / `Symbol.dispose`; zero stop-the-world pauses; trivial zero-copy handoff to Home-native threads (`atomic_fetch_add`/`sub` on `Send`/`Sync` shared objects, non-atomic RC on thread-local objects); tiny standalone binaries linking only `libSystem` / `libc`.
- *Cons*: Reference cycles require `weak` references or an opt-in backup cycle breaker (`bacon-rajan` trial deletion on suspect roots) for cyclic object graphs.

#### C) Arena / Region-Only Allocation

- *Pros*: Fastest allocation and bulk free for request-scoped HTTP handlers.
- *Cons*: Unbounded memory growth for long-lived caches, queues, and stateful server objects unless combined with a general reclaiming allocator.

**Chosen**: **Option B (Escape Analysis + Reference Counting on `NativeAllocator`)**

**Rationale**:

1. Aligns AOT TypeScript with Home's ownership/slab-allocator architecture (#797) and multi-core threading model (#805, #807, #812) without embedding a second GC alongside JSC.
2. Escape analysis eliminates most heap traffic for fixed-shape numeric/struct classes (`Vec2`, AST/request helpers), matching C/Rust latency and RSS.
3. Non-atomic RC for thread-local objects and atomic RC for `Send`/`Sync` shared objects avoids global locks while guaranteeing deterministic reclamation.
4. For cyclic graphs in general TS code, an opt-in suspect-buffer cycle collector (and `weak` field annotation in sound mode) prevents leaks without paying tracing-GC costs on acyclic workloads.

---

### D016: Hybrid AOT + JIT Boundary Rule for JSC GC Heap Objects

**Status**: Decided: Pinned External Handles + Unboxed Value Crossing (Option B)
**Priority**: HIGH
**Decided**: 2026-12-14
**Tracking**: #815

**Context**:
In hybrid execution (`home run` with AOT-compiled sound-typed modules registered alongside JSC JIT code in one process), values cross between native AOT functions (registered through FFI call stubs) and JSC's garbage-collected heap. AOT machine code does not emit JSC GC write barriers or conservative stack maps for moving objects, so a clear ownership and pinning rule is required.

**Options**:

**A) Allocate AOT Objects Directly Inside the JSC GC Heap**

- *Pros*: Direct property access from JS without wrapper indirection.
- *Cons*: Forces AOT code to emit JSC GC write barriers, safepoints, and precise stack maps on every call and allocation, coupling native codegen to WebKit internal ABI changes.

**B) Unboxed Scalars + Pinned External Handle Table / Typed Backing Buffers**

- *Pros*: Scalars (`number`/`i64`/`f64`/`boolean`) cross unboxed in registers via C ABI FFI stubs; fixed-layout structs and typed arrays cross via pinned backing pointers (`TypedArray`/`SharedArrayBuffer` pinned across the FFI frame, or `SharedHeader` refcounted handles per D014) whose addresses never move while AOT code executes; dynamic JS objects remain inside the JSC heap and cross only via validated boundary copies (`validate<T>`, #789) or explicit host callbacks. Zero JSC GC stack-map coupling; safe under aggressive GC cycles.
- *Cons*: Dynamic JS objects cannot be mutated in-place by AOT code without crossing a validated boundary or handle accessor.

**Chosen**: **Option B (Unboxed Scalars + Pinned External Handle Table / Typed Backing Buffers)**

**Rationale**:

1. Keeps AOT codegen completely decoupled from WebKit/JSC GC internals while preserving C-level loop performance.
2. Reuses D014's `SharedHeader` refcounting and D015's RC + `NativeAllocator` model across both standalone and hybrid execution.
3. Under GC stress (`Bun.gc(true)` during bidirectional boundary traffic), pinned buffers and refcounted handles cannot be collected or relocated mid-call.

---

### D017: Whole-Program JS/TS AOT Architecture (`zig-js` Zero-JIT `libhome-aot-rt`, Unified SSA AOT IR, & Single-Binary `home`)

**Status**: Decided (Epic `#1070`, Tracking `#1071`)  
**Priority**: HIGH  
**Decided**: 2026-12-14  
**Tracking**: #1070, #1071

**Context**:
Epic `#814` delivered an initial HIR-to-AArch64 spike (`packages/ts_aot/src/ts_aot.zig`, `#800`) for a small integer/fixed-class subset and an FFI hybrid runner (`#815`, `D016`), while standalone JS/TS apps still append source text onto `home-tool` (`47 MB`, `HOMESTA1`/`HOMEBC01`) or `home-app` (`~5 MB`, bytecode interpreter eagerly evaluating 29 JS builtin shims on startup).

To compile arbitrary real-world multi-megabyte TypeScript/JavaScript applications and `node_modules` (CLI tools, TUI agents such as Claude Code, HTTP servers, desktop apps) ahead-of-time to native machine code—targeting **≥ 40% lower memory**, **≥ 40% lower CPU**, **≥ 30% faster cold startup**, and **≥ 25% smaller binaries**—while retiring both `home-tool` and `home-app` into a single `home` binary, Home adopts the following architecture.

**Options Considered**:

1. **Fork/patch C++ WebKit/JavaScriptCore (Bun-style `Source/JavaScriptCore/aot`)**
   - *Pros*: Reuses JSC `Structure`/GC directly.
   - *Cons*: Heavy C++ fork maintenance, multi-hour builds, ~40–50 MB baseline binary footprint, external WebKit checkout coupling, harder cross-compilation to Windows/Linux.
2. **Pure zero-runtime native subset only (extending `#800` without JS runtime)**
   - *Pros*: Sub-100 KB binaries, C/Rust speed.
   - *Cons*: Cannot compile dynamic npm packages, `JSON.parse`, closures/prototypes/exceptions/async, or real-world TypeScript applications.
3. **`zig-js` Zero-JIT Modular AOT Runtime (`libhome-aot-rt`) + Dual-Tier SSA AOT IR + Single Unified `home` Binary**
   - *Pros*: 100% Zig stack end-to-end (`ts_lexer` → `ts_parser` → `hir` → `ts_checker` → `bundler` → `ts_aot` → `codegen` → `zig-js`), 53,175/53,175 Test262 conformance, 2.3–2.5× faster than JSC, ~1.5–5 MB trimmed native binaries, zero `MAP_JIT` (App Store / sandbox safe), native macOS/Linux/Windows cross-compilation via bundled LLD, and retires `home-tool` & `home-app` completely.

**Chosen**: **Option 3 (`zig-js` Zero-JIT `libhome-aot-rt` + Unified SSA AOT IR + Single-Binary `home`)**

**Architectural Specification**:

1. **Zero-JIT Modular Runtime (`libhome-aot-rt`)**:
   - Compiled from `pantry/zig-js` with comptime switches `-Denable-jit=false`, `-Denable-parser=false`, `-Denable-vm=false`, and `-Daot-runtime=true` (emitting `-ffunction-sections -fdata-sections` archives so `--gc-sections` / `-dead_strip` / `/OPT:REF` strips every unreachable builtin).
   - Two prebuilt variants per target (`darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`, `windows-x64`, `windows-arm64`): `libhome-aot-rt-noeval.a` (zero JIT, zero parser, zero VM) and `libhome-aot-rt-eval.a` (zero JIT, slim bytecode VM retained only when `eval`/`new Function` is statically reachable).
   - The 29 embedded JS builtin shims in `packages/runtime/src/jsc/tool_builtins.zig` are AOT-precompiled into modular, lazily initialized `.o` archive members—eliminating all 29 runtime `evalBuiltin()` parse/compile passes at startup.

2. **Dual-Tier Whole-Program Native Lowering (100% Reachable Functions Native)**:
   - Every reachable JS/TS function (app + `node_modules` + used built-in shims) lowers through a target-independent block-argument **SSA AOT IR** (`packages/ts_aot/src/ir.zig`, aligned with `D007`) to native AArch64 and x86-64 `.o`/`.obj` object files:
     - **Tier A (Unboxed / Direct-Offset Fast Path)**: Statically proven types/shapes (`ts_checker`, `home.sound`, RFC `#817` machine types, closed-world shape inference) compile to unboxed `i32`/`i64`/`f64`/`bool` registers, single-instruction fixed-offset `AotObject` loads (`ldr`/`mov [base + off]`), stack-promoted non-escaping objects (SROA), and devirtualized static `BL`/`CALL`.
     - **Tier B (NaN-Boxed Native JS Path)**: Dynamic/untyped JS & npm code compiles to native machine code operating on `zig-js`'s 64-bit `NanBox` `Value` (`0xFFF8_...`, `nanbox.zig`) calling `__home_rt_*` helpers—zero bytecode interpreter dispatch, zero JIT threads, zero source text in RAM.
   - `--pure-native` / `--no-runtime` preserves `#800`'s zero-runtime path (`libSystem`/`libc` only) for sound-mode systems modules.

3. **`AotObject` & `.rodata` `CompiledShape` Memory Layout**:
   ```text
   AotObjectHeader (GC-managed cell, NanBox Tag.object = 1):
     +0x00: gc_header: u64            // zig-js GC mark/age/kind header
     +0x08: shape: *const CompiledShape // immutable .rodata pointer (zero heap alloc)
     +0x10: flags: u32                // sealed | frozen | extensible | has_overflow
     +0x14: prop_count: u32           // inline fixed slot count
     +0x18: inline_slots: [N]u64      // fixed-offset fields (unboxed scalar OR NanBox)
     +0x18+8N: overflow: ?*OverflowMap // null unless dynamic expando property added

   CompiledShape (.rodata constant):
     shape_id: u32 | flags: u32 | slot_count: u16 | unboxed_bitmap: u16
     keys: [*]const StaticAtom | fields: [*]const FieldDesc
     vtable: ?*const VTable | proto: ?*const CompiledShape
   ```
   - `unboxed_bitmap` tells `zig-js`'s moving generational GC (`gc.zig`) which inline slots hold unboxed scalars vs GC-traced `NanBox` pointers (zero write-barrier cost on numeric mutations; full interop with `Object.keys`, `JSON.stringify`, `for..in`, prototypes, and dynamic overflow promotion).

4. **Precise AOT GC Safepoint Stack Maps (`.home_stackmaps`)**:
   - Read-only binary table keyed by return PC (`{ return_pc_rel: i32, frame_size: u32, reg_bitmap: u32, stack_slot_bitmap_offset: u32 }`) emitted at every call & allocation safepoint.
   - Zero instruction overhead when GC does not trigger; exact relocation of live `NanBox` roots in AOT frames and callee-saved registers during moving-nursery compaction.

5. **`--eval` and `--trim` Contracts**:
   - `--eval=auto` (default): Static reachability scans for `eval`, `new Function`, `node:vm`, and dynamic `import(expr)`. When unreachable, links `libhome-aot-rt-noeval.a` (zero parser/VM). `--no-eval` fails closed if dynamic evaluation is reachable.
   - `--trim[=auto|aggressive|off]`: Static API reachability produces a `RuntimeFeatureManifest` bitmask; unreachable `node:*`/`bun:*`/`home:*`/`Intl`/`Temporal`/`Wasm`/`SQLite`/`TLS` objects are dead-stripped by the linker and bound to compact `ERR_FEATURE_REMOVED` stubs (overridable via `--keep=<feature>`).
   - `--explain[=text|json]` (`HM9103`–`HM9115`): Impact-ranked deoptimization report sorted from highest hot-path/size penalty to lowest with actionable TypeScript fix hints.

6. **Single-Binary Consolidation (Retire `home-tool` & `home-app`)**:
   - `home` (`src/main.zig`) links `pantry/zig-js` directly (`use_zig_js = true` default across macOS, Linux, Windows), absorbing `tool_runtime` (`home run`/`eval`/`test`/`check`/`build`/`compile`) and retiring `home-tool`.
   - `home compile --aot --trim [--windows-gui] [--macos-app]` replaces `home-app` trailer-appended stubs completely, retiring `app_main.zig`, `tool_app_runtime.zig`, and `build-home-app-binaries` CI jobs so **only `home`** ships.

---

## Decision Process

**How to make decisions**:

1. **Research**: Gather data, build prototypes, study prior art
2. **Document**: Write options in this file with pros/cons
3. **Discuss**: Get feedback (Discord, GitHub issues)
4. **Prototype**: Build smallest test to validate
5. **Decide**: Choose based on goals (speed, safety, DX)
6. **Ship**: Implement and iterate
7. **Review**: Revisit if problems emerge

**Decision Criteria Priority**:

1. Compile time performance (beat Zig)
2. Runtime performance (match Zig)
3. Developer experience (beat Rust)
4. Safety (beat C/Zig, approach Rust)
5. Simplicity (implementation and mental model)

---

## Versioning Strategy

**How decisions evolve**:

- **Phase 0-1** (Months 1-8): High flexibility, iterate rapidly
- **Phase 2-3** (Months 9-14): Stabilizing, breaking changes allowed with notice
- **Phase 4-5** (Months 15-20): Limited breaking changes
- **Phase 6** (Months 21-24): No breaking changes, 1.0 prep

**After 1.0**:

- Breaking changes only in major versions
- Deprecation warnings for 2+ minor versions
- Edition system (like Rust) if needed

---

**Last Updated**: 2025-10-21  
**Next Review**: When starting each phase  
**Decision Template**: See D001 format above
