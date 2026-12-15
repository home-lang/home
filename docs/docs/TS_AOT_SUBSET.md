---
title: TypeScript AOT Compilation
description: "Specification for whole-program JS/TS ahead-of-time compilation and the statically resolvable pure-native TypeScript subset."
---

# TypeScript AOT Compilation & Pure-Native Subset Specification

Home supports two unified Ahead-of-Time (AOT) compilation modes for TypeScript and JavaScript (see [DECISIONS.md (D017)](./DECISIONS.md#d017-whole-program-jsts-aot-architecture-zig-js-zero-jit-libhome-aot-rt-unified-ssa-aot-ir--single-binary-home), Epic `#1070`):

1. **Whole-Program JS/TS AOT (`home compile` / `home build --compile --aot [--trim] [--explain]`)**: Compiles **100% of reachable JS/TS modules and `node_modules`** via Home's typed SSA AOT IR into native AArch64 / x86-64 machine code linked against `libhome-aot-rt` (zero-JIT, optional-parser/VM, tree-shakeable `zig-js` runtime). Statically proven code lowers to **Tier A** (unboxed scalars + fixed-offset `.rodata` `CompiledShape`/`AotObject` loads); dynamic JS lowers to **Tier B** (NaN-boxed native machine code with zero bytecode interpreter loop and zero JIT).
2. **Pure-Native Zero-Runtime Subset (`home compile --pure-native` / `--no-runtime`)**: Compiles the statically resolvable TypeScript subset below (`packages/ts_aot`, `#800`) directly to standalone native executables linking only against the platform C library (`/usr/lib/libSystem.B.dylib` on macOS, POSIX/libc on Linux) with zero JS runtime dependency.

See [DECISIONS.md (D015)](./DECISIONS.md#d015-memory-management-for-aot-compiled-typescript-rc--escape-analysis-vs-tracing-gc) for the pure-native RC + escape-analysis memory model, [DECISIONS.md (D017)](./DECISIONS.md#d017-whole-program-jsts-aot-architecture-zig-js-zero-jit-libhome-aot-rt-unified-ssa-aot-ir--single-binary-home) for the whole-program `libhome-aot-rt` architecture, and [RFC-MACHINE-NUMBER-TYPES.md](./RFC-MACHINE-NUMBER-TYPES.md) for machine number types and fixed-layout structs.

## 1. Pipeline

```text
.ts source
  -> ts_lexer + ts_parser  -> HIR (SoA)
  -> ts_checker            -> verified static types (zero errors; sound mode recommended)
  -> ts_aot                -> native AArch64 / x86-64 machine code (PIE Mach-O / ELF64 + DWARF v4)
```

Programs with type errors fail closed before lowering. Dynamic constructs outside the AOT subset are rejected with a clear diagnostic unless explicitly routed across the `extern "js"` boundary.

## 2. Statically Resolvable Subset (Lowered Directly to Native)

| Construct | Native Representation | Notes |
| --- | --- | --- |
| `number` (integer-proven / `i64` / `i32` / `f64`) | Unboxed 64-bit register (`i64` for integer subset, IEEE-754 `f64` for fractional values, or explicit `i32`/`u32`/`f32` per RFC) | Zero boxing; overflow and division semantics follow checked/sound rules |
| `boolean` | 1-bit logical value in GPR (`0` / `1`) | Branching lowers directly to native conditional branches |
| `string` literals & UTF-8 slices | Static read-only UTF-8 bytes (`ptr`, `len`) | Interned into `__TEXT`/`.rodata` |
| Functions & recursion | Direct AAPCS64 / SysV AMD64 native calls (`BL` / `CALL`) | Up to 8 register args (arm64) / 6 (x86-64) |
| Classes with fixed shape | Contiguous fixed-offset record (`field[i]` at `base + i * 8`), stack-promoted by escape analysis or slab-allocated via `NativeAllocator` / `malloc` + RC/auto-drop | No hidden classes, inline caches, or runtime property addition (`delete` / expando properties disallowed) |
| Instance methods & constructors | Static direct calls with `this` passed in arg 0 (`x0` / `rdi`) | Virtual dispatch (`extends` overrides) uses a static per-class vtable |
| Control flow | `if`/`else`, `while`, `for`, `return`, blocks, comparisons, compound assignment, `++`/`--` | Direct basic-block lowering |
| Closures & arrow functions | Flat environment struct `{ fn_ptr, captured_fields... }` | Non-escaping closures are stack-allocated; escaping closures use RC |
| Generics | Monomorphized per concrete type-argument tuple | Zero runtime type-erasure boxing |
| Discriminated unions | Tagged union `{ tag: u32, payload: union }` | Exhaustive `switch (x.kind)` lowers to a jump table |
| `console.log(...)` | Native decimal/string formatter writing to stdout (`_write` / `SYS_write`) | Output matches Node.js formatting byte-for-byte |

## 3. Constructs Outside the Subset (`extern "js"` Fallback)

Constructs that require a dynamic JS engine cannot lower to standalone native code without JSC:

- `eval(...)`, `new Function(...)`, `with (...)`
- `Proxy`, `Reflect` dynamic traps, `Object.defineProperty` on fixed-shape classes
- Dynamic `delete obj[k]`, runtime prototype mutation (`Object.setPrototypeOf`, `__proto__`)
- Untyped `any` values whose property layout or call signature is unknown at compile time
- Dynamic `import()` of arbitrary unanalyzed modules

### Escape Hatch: `extern "js"`

A module compiled for hybrid execution (see `#815`) declares dynamic host functions or objects via an explicit typed boundary:

```ts
extern "js" {
  function fetchJson(url: string): unknown;
}
```

- At the boundary, generated entry/exit guards validate shapes (`validate<T>`, `#789` / `#816`) before values enter sound AOT code.
- In standalone `--no-js` / pure-native mode, any call to `extern "js"` or unmodeled dynamic construct is a compile-time error rather than silently embedding JSC.

## 4. Current Spike Implementation (`packages/ts_aot`)

`packages/ts_aot/src/ts_aot.zig` implements the initial HIR-to-native spike:

- Parses and type-checks `.ts` source with `ts_parser` and `ts_checker`.
- Lowers functions, recursion, locals, loops, conditionals, fixed-shape classes (fields, constructors, `new`, `this.field` reads/writes, instance methods), arithmetic/comparisons, and `console.log(...)` directly from HIR to standalone PIE binaries (Mach-O arm64 with `libSystem.B.dylib` only, and ELF64 for Linux).
- Verified spike samples:
  - `examples/ts_aot/fib.ts` (recursive + iterative Fibonacci)
  - `examples/ts_aot/point_class.ts` (fixed-layout `Vec2` class with methods and allocations)
