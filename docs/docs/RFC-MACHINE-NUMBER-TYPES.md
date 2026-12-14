---
description: "Public RFC proposing machine number types (i8-i64, u8-u64, f32, f64), fixed-layout value structs, sealed classes, and dense numeric arrays for Home Sound TypeScript."
---

# RFC: Machine Number Types and Fixed-Layout Structs for Sound TypeScript

**Status**: Draft + Prototype Implemented (`#817`)  
**Related**: `#784` (Sound Mode), `#819` (Sound-Driven JIT Emit), `#800` (HIR → Native AOT), `#812` (Shared Objects), `#814` (Epic)

## 1. Motivation

Standard TypeScript models every numeric value as IEEE-754 double-precision `number` (or arbitrary-precision `bigint`), allows arbitrary runtime property additions on objects, and permits sparse/holey arrays. That works well for dynamic JavaScript ergonomics, but forces JIT and AOT compilers to box values, emit overflow/double-deopt checks, and guard hidden-class transitions.

Home's opt-in **Sound TypeScript Mode** (`home.sound`, `#784`) already closes TypeScript's core unsoundness holes (`HM9001`–`HM9008`). This RFC extends sound mode with **machine number types**, **fixed-layout value structs**, **sealed classes**, and **dense numeric arrays** so TypeScript code can achieve systems-level AOT and JIT performance while remaining valid, erasable TypeScript that runs unchanged on standard JS runtimes.

## 2. Machine Number Types

### 2.1 Type Hierarchy & Subtyping

Home Sound Mode introduces ten built-in machine numeric types:

| Type | Width | Representation | JS Supertype | Range |
| --- | --- | --- | --- | --- |
| `i8` | 8-bit | Signed 2's complement | `number` | −128 .. 127 |
| `i16` | 16-bit | Signed 2's complement | `number` | −32,768 .. 32,767 |
| `i32` | 32-bit | Signed 2's complement | `number` | −2,147,483,648 .. 2,147,483,647 |
| `i64` | 64-bit | Signed 2's complement | `bigint` | −2^63 .. 2^63−1 |
| `u8` | 8-bit | Unsigned integer | `number` | 0 .. 255 |
| `u16` | 16-bit | Unsigned integer | `number` | 0 .. 65,535 |
| `u32` | 32-bit | Unsigned integer | `number` | 0 .. 4,294,967,295 |
| `u64` | 64-bit | Unsigned integer | `bigint` | 0 .. 2^64−1 |
| `f32` | 32-bit | IEEE-754 single | `number` | ±3.4028235e38 |
| `f64` | 64-bit | IEEE-754 double | `number` | ±1.7976931348623157e308 |

Subtyping and mixing rules under `home.sound`:

- **Widening to JS supertype**: `i8`/`i16`/`i32`/`u8`/`u16`/`u32`/`f32`/`f64` are subtypes of `number`; `i64`/`u64` are subtypes of `bigint`. Passing an `i32` to a `number`-accepting JS API is always valid with zero runtime conversion.
- **No implicit cross-width/cross-signedness mixing (`HM9009`)**: Mixing distinct machine numeric types in assignments, binary arithmetic/bitwise operations, calls, or returns (e.g. `i32` assigned to `u32`, `i32 + f64`, or passing `i32` where `u32` is expected) emits `HM9009`. Explicit conversion intrinsics (`i32(x)`, `u32(x)`, `f64(x)`, `i64(x)`) make width and signedness changes auditable.
- **Numeric literals**: Integer/float literals adopt the expected machine numeric type in contextual position (e.g. `const x: i32 = 42;`, `const y: i64 = 10n;`).

### 2.2 Arithmetic Overflow Semantics

- **Default in debug / sound checked builds**: Checked integer arithmetic (`+`, `-`, `*`) traps/throws `RangeError` on signed/unsigned overflow in AOT debug builds and emits exact width clamping in JS/JIT mode.
- **Explicit wrapping & saturating intrinsics**: `wrappingAdd<T>(a, b)`, `wrappingSub<T>(a, b)`, `wrappingMul<T>(a, b)`, `saturatingAdd<T>(a, b)`, and `saturatingSub<T>(a, b)` lower directly to 32-bit `((a + b) | 0)` / `Math.imul(a, b)` on JIT (`sound_jit_int_arith_hints`, `#819`) and unboxed native `add`/`sub`/`imul` instructions on AOT (`#800`).
- **Bitwise ops on `i32`/`u32`**: Always wrapping 32-bit, matching ECMAScript `ToInt32`/`ToUint32` bit-for-bit.

## 3. Fixed-Layout Value Structs and Sealed Classes

### 3.1 Sealed Classes (Valid TypeScript Syntax Today)

A class marked with `@sealed` (or declared inside a sound-mode module with all public fields initialized in declaration order) guarantees:

1. No dynamic property addition or deletion after construction (`Object.seal` semantics in debug/boundary checks; zero hidden-class transitions under `sound_jit_preinit_class_fields` in `#819`).
2. Fixed field offsets in AOT native compilation — field reads compile to single base+offset loads with zero inline-cache guards.

### 3.2 Fixed-Layout Value Structs (Copy Semantics)

```ts
// Declaration-compatible syntax (phase 1, valid TS today via ambient helper):
type Vec3 = Struct<{ x: f64; y: f64; z: f64 }>;

// Proposed surface syntax (phase 2, aligned with TC39 Structs):
// struct Vec3 { x: f64; y: f64; z: f64; }
```

Value structs forbid prototype mutation, forbid `delete`, store fields inline in declaration order with C/Home natural alignment, and pass by value (or unboxed in registers) in AOT mode while erasing to frozen/sealed plain JS objects or `DataView`/`TypedArray`-backed views on the JIT path.

## 4. Dense Arrays and Typed-Array Backing

Under `home.sound`:

- Standard `T[]` already enforces `noUncheckedIndexedAccess` (`T | undefined` on read) and invariance (`HM9004`).
- `readonly f64[]` / `readonly i32[]` / `DenseArray<T>` guarantee zero holes (`0 <= i < length` always initialized):
  - **JS/JIT path**: `sound_jit_typed_array_numeric` (`#819`) can lower proven numeric-literal `readonly number[]` / `f64[]` initializers to `new Float64Array([...])` (and `Int32Array` for `i32[]`) where beneficial.
  - **AOT path**: Lowers to a contiguous `(ptr, len, cap)` buffer of unboxed machine values with single-instruction bounds checks.

## 5. JS Erasure vs. AOT Guarantees

Every Phase-1 construct stays **100% valid TypeScript**:

1. **Standard TS/Bun/Node compatibility**: Ambient declarations (`type i32 = number & { readonly __brand_i32?: never }`, or plain ambient aliases) let standard `tsc` and JS runtimes execute the exact same `.ts` file with zero custom bundler required.
2. **Home Sound Mode (`--home-sound`)**: Recognizes `i8`–`i64`, `u8`–`u64`, `f32`, `f64` natively without needing ambient imports and enforces `HM9009` on cross-type mixing.
3. **Home JIT Emit (`#819`)**: Emits `((a + b) | 0)` / `Math.imul` for `i32`, pre-initialized class shapes for sealed classes, and optional `Float64Array` lowering for dense numeric arrays.
4. **Home AOT (`#800`)**: Uses the exact machine bit-width, signedness, and struct layout directly in native x86-64 / AArch64 codegen without boxing or GC barriers on numeric arrays/structs.

## 6. Relationship to TC39 Proposals

- **TC39 Type Annotations (Stage 1)**: Phase-1 machine number types (`: i32`, `: f64`) and `Struct<{ ... }>` are purely type-level annotations that strip cleanly to valid JavaScript — fully compatible with type-stripping runtimes.
- **TC39 Structs & Shared Structs (Stage 1–2)**: Fixed-layout sealed classes and `struct` declarations align directly with TC39's fixed-shape `struct` semantics (and bridge into `#812` shared structs across JS workers and Home-native threads).
- **TC39 Records & Tuples (withdrawn / evolved into Composites)**: Value-equality composite records are orthogonal; Home's value structs focus on fixed memory layout and unboxed numeric fields for AOT/JIT speed.

## 7. Prototype Verification & Benchmark Results

### 7.1 Checker Prototype (`HM9009`)

Implemented in `packages/ts_checker/src/lower.zig`, `packages/ts_checker/src/check.zig`, and `packages/ts_diagnostics/src/ts_diagnostics.zig`:

- `home.sound` recognizes `i8`, `i16`, `i32`, `i64`, `u8`, `u16`, `u32`, `u64`, `f32`, `f64` as built-in subtypes of `number` / `bigint`.
- Same-type arithmetic, literals, and widening to `number`/`bigint` pass with zero errors.
- Mixing distinct machine numeric types (`i32` → `u32`, `i32 + f64`, passing `i32` to `u32` param, returning `u32` from `i32` fn) emits `HM9009`.

### 7.2 Benchmark Kernel (`bench/sound_numeric_kernel.ts`)

20,000,000-iteration linear congruential PRNG + checksum loop measured live on Apple Silicon (Bun/JSC):

| Variant | Types | Elapsed (20M iters) | Speedup | Checksum Result |
| --- | --- | --- | --- | --- |
| `checksumPlain` | Plain TS `number` (`% 2**32`) | 841.49 ms | 1.00× | `1157830272` |
| `checksumI32` | Sound `i32` (`Math.imul` + `\| 0`) | 19.43 ms | **43.31×** | `1157830272` |

Both variants produce identical checksum output (`1157830272`), demonstrating the magnitude of gains unlocked when sound machine numeric types eliminate 64-bit float/modulo overhead even before full native AOT lowering (`#800`).
