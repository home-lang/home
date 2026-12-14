---
description: "RFC 0001 proposing machine number types (i8-i64, u8-u64, f32, f64), fixed-layout value structs, sealed classes, and dense arrays for sound TypeScript in Home."
---

# RFC 0001: Machine Number Types and Fixed-Layout Structs for Sound TypeScript

- **Issue**: `#817` (part of `#814`)
- **Status**: Draft RFC
- **Date**: 2026-12-14
- **Depends on**: `#782`, `#784`
- **Related**: `#800`, `#812`, `#818`

## Motivation

Standard TypeScript models every numeric value as a single IEEE-754 `f64` (`number`) or arbitrary-precision `bigint`, every object as an open dictionary whose shape can mutate at runtime, and every `T[]` as a potentially sparse array. To compete directly with Rust and C in AOT-compiled Home builds (`#800`, `#818`) while keeping the same source runnable on any standard JS engine, sound TypeScript needs opt-in machine numeric types, fixed-layout value structs, sealed classes, and dense numeric arrays that erase cleanly to plain JavaScript.

## 1. Machine Numeric Types

### Type Hierarchy

Under `home.sound` (`#784`), Home introduces nominal primitive types backed by native machine widths:

| Type | Width | Domain | JS Supertype |
| --- | --- | --- | --- |
| `i8`, `i16`, `i32` | 8/16/32-bit signed | Exact integers | `number` |
| `u8`, `u16`, `u32` | 8/16/32-bit unsigned | Exact non-negative integers | `number` |
| `f32`, `f64` | 32/64-bit IEEE-754 | Floating point | `number` |
| `i64`, `u64` | 64-bit signed/unsigned | 64-bit integers | `bigint` |

### Assignability & Arithmetic Semantics

- **No implicit cross-width mixing**: Mixing `i32` and `u32`, `i32` and `f64`, or `i64` and `number` in binary operations produces an `HM` sound-mode diagnostic (`HM9010`), requiring an explicit conversion (`i32(x)`, `f64(x)`, `u32.wrap(x)`).
- **Explicit overflow policy**:
  - Default `+`, `-`, `*` on integer types use **checked arithmetic** (trap/throw `RangeError` on overflow in debug/safe AOT, matching Home's `D006` integer overflow rule).
  - Explicit wrapping helpers (`i32.wrapAdd`, `u32.wrapMul`, or bitwise ops `|`, `&`, `^`, `<<`, `>>`, `>>>`) lower directly to wrapping machine instructions with zero branch overhead.
- **Plain-JS Erasure**:
  - `i8`–`i32` and `u8`–`u32` erase to JS `number` (with `| 0` / `>>> 0` on wrapping boundaries and `Math.fround(...)` for `f32`).
  - `i64` / `u64` erase to `bigint` (`BigInt.asIntN(64, ...)` / `BigInt.asUintN(64, ...)`).
  - Under AOT (`#800`), all machine numbers live unboxed in CPU registers (`w0`/`x0`/`s0`/`d0` on AArch64, `eax`/`rax`/`xmm0` on x86-64).

## 2. Fixed-Layout Structs & Sealed Classes

### Valid-TypeScript Surface (Zero Parser Breakage)

To stay 100% compatible with existing TypeScript editors, formatters, and `tsc`, the initial surface uses ambient declaration intrinsics and JSDoc/decorator annotations:

```ts
import type { Struct, Sealed, i32, f64, DenseArray } from "home:types";

/** @struct */
interface Body extends Struct<{
  x: f64;
  y: f64;
  z: f64;
  vx: f64;
  vy: f64;
  vz: f64;
  mass: f64;
}> {}
```

- **Fixed-Layout Value Structs (`Struct<T>`)**:
  - Fields are laid out contiguously in declaration order (natural alignment, C ABI compatible with Home structs and `#812` shared objects).
  - No prototype chain mutation, no `delete`, no dynamic property addition (`Object.seal` semantics enforced statically by `home.sound`).
  - Copy-by-value semantics on assignment for small structs; pass-by-const-ref optimization under AOT.
  - Erases to plain frozen/monomorphic JS object literals for JIT hidden-class stability (`#819`).
- **Sealed Classes (`@sealed` / `Sealed`)**:
  - Closed set of instance fields known at compile time; no subclassing outside the declaring module unless explicitly marked open; no dynamic expando properties.
  - Enables direct fixed-offset field loads and devirtualized method calls in AOT and JIT.

## 3. Dense Arrays & Typed-Array Backing

- `DenseArray<T>` (and `T[]` under `home.sound` when element type `T` is a machine number or `Struct`):
  - Statically forbids sparse hole creation (`delete arr[i]`, writing past `arr.length`).
  - For machine numeric element types (`i8`–`u64`, `f32`, `f64`), erases to the matching JS `TypedArray` (`Int32Array`, `Float64Array`, `BigInt64Array`, etc.) on JIT and lowers to a contiguous `{ ptr, len, cap }` native slice under AOT.
  - For `Struct<S>` elements, lowers to a contiguous struct-of-values slab (zero per-element heap allocation or GC header).

## 4. Relationship to TC39 Proposals

- **TC39 Type Annotations**: All proposed types live purely in type positions (`import type { i32, f64, Struct } from "home:types"`), so any engine implementing TC39 type stripping executes the exact same file without build steps.
- **TC39 Structs (`proposal-structs`)**: `Struct<T>` and `@sealed` map 1:1 onto TC39 `struct` / `shared struct` semantics (`#812`), allowing seamless adoption of native syntax once standardized.
- **TC39 Records & Tuples**: Readonly value structs align with immutable structural value semantics while preserving explicit machine field widths.

## 5. Implementation Roadmap

1. **Checker Prototype**: Add machine numeric intrinsics (`i8`–`u64`, `f32`, `f64`) to `packages/ts_checker` under `home.sound` with `HM9010` diagnostics on implicit cross-width mixing.
2. **JIT-Friendly Emit (`#819`)**: Emit monomorphic object shapes, `Math.fround` / `| 0` / `>>> 0` hints, and `TypedArray` allocations for `DenseArray<f64>` / `DenseArray<i32>`.
3. **AOT Lowering (`#800`, `#815`)**: Lower unboxed machine numbers, stack/slab structs, and bounds-checked dense arrays directly to native x86-64 / AArch64 code and re-measure `bench/compute/` (`#818`) against C and Rust.
