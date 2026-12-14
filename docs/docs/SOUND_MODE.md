---
description: "Specification for Home's opt-in sound TypeScript mode (home.sound), documenting each closed unsoundness hole, its HM diagnostic code, and explicit escape hatches."
---

# Home Sound TypeScript Mode (`home.sound`)

Standard TypeScript preserves several deliberate unsoundness holes for JavaScript ergonomics: bivariant method parameters, mutable array covariance, readonly-to-mutable aliasing, unchecked `as` downcasts, non-null `!` assertions, explicit `any`, comment suppressions, and unverified type predicates.

Home's checker reproduces standard `tsc` semantics by default (100% conformance parity). When `home.sound` is enabled, Home closes each hole with an `HM900x` diagnostic so programs that type-check cleanly can be executed with stronger runtime guarantees and lowered directly by JIT/AOT optimizations (`#784`, `#814`).

## Enabling Sound Mode

- **CLI**: `home run --sound entry.ts` or `home tsc --home-sound`
- **Project config (`bunfig.toml` / `home.toml`)**:

  ```toml
  [run]
  check = true
  sound = true
  ```

- **Environment**: `HOME_RUN_SOUND=1`

Enabling `home.sound` automatically enforces `strict`, `noUncheckedIndexedAccess`, and `exactOptionalPropertyTypes`.

## Soundness Rules & Escape Hatches

| Code | Unsoundness Hole | Sound Mode Rule | Escape Hatch |
| --- | --- | --- | --- |
| `HM9001` | Explicit `any` | Rejects explicit `any` type annotations, assertions, and generic arguments. | Use `unknown` + narrowing or `validate<T>(x)` (`#789`). |
| `HM9002` | Checker-synthesized unmodeled `any` | Surfaces internal checker recovery fallbacks via `--home-list-unmodeled-any` (`#783`). | Fix/narrow the unmodeled construct; tracked by CI ratchet. |
| `HM9003` | `readonly` → mutable assignment | Rejects assigning `readonly T[]` or `{ readonly x: T }` to a mutable target. | Copy (`[...arr]`, `{ ...obj }`) or accept `readonly` in the callee. |
| `HM9004` | Method bivariance & mutable array covariance | Enforces strict contravariance on method parameters and invariance on mutable `T[]` / container element types. | Use `readonly T[]` for covariant read-only views. |
| `HM9005` | Unchecked `as` downcast | Rejects `expr as Narrower` narrowing assertions that lack a runtime proof. | Narrow via control flow, `instanceof`, or `validate<T>(expr)`. |
| `HM9006` | Non-null assertion (`!`) | Rejects postfix `expr!` without narrowing proof. | Check `if (expr == null) throw ...` or use `??`. |
| `HM9007` | Suppression directives | Rejects `@ts-ignore` and `@ts-expect-error` directives that silence type errors. | Fix the underlying type error or isolate behind a typed boundary. |
| `HM9008` | Unverified user type predicate (`x is T`) | Requires user-defined type predicates to be structurally verified or backed by a generated validator. | Use `validate<T>` (`#789`) or exhaustive discriminant narrowing. |
| `HM9009` | Mixed machine numeric types (`i8`–`i64`, `u8`–`u64`, `f32`, `f64`) | Rejects implicitly mixing distinct machine numeric types in assignments, arithmetic, calls, and returns. | Convert explicitly (`i32(x)`, `f64(x)`) or widen to `number`/`bigint`. See [RFC-MACHINE-NUMBER-TYPES.md](./RFC-MACHINE-NUMBER-TYPES.md). |

## Default Mode Compatibility

With `home.sound` disabled (the default), **zero** `HM900x` diagnostics are emitted and TypeScript conformance behavior is unchanged.

## Real-Project Baseline: Pinned Zod 4.5.2 (106 files)

Running `home-tsc --project tsconfig.benchmark.json --noEmit --pretty false --home-sound --home-list-unmodeled-any` on the pinned 106-file Zod 4.5.2 production corpus (`ReleaseSmall`, Apple M3 Pro, 48s elapsed):

| Diagnostic | Rule | Count |
| --- | --- | --- |
| `HM9001` | Explicit `any` | 581 |
| `HM9003` | `readonly` → mutable assignment | 0 |
| `HM9004` | Method bivariance / mutable array covariance | 5 |
| `HM9005` | Unchecked `as` downcast | 155 |
| `HM9006` | Non-null assertion (`!`) | 90 |
| `HM9007` | Suppression directives (`@ts-ignore` / `@ts-expect-error`) | 15 |
| `HM9008` | Unverified user type predicate (`x is T`) | 7 |
| **Total sound errors** | `HM9001`, `HM9003`–`HM9008` | **853** |
| `HM9002` (opt-in warning) | Checker-synthesized unmodeled `any` | 10 |
| `TS*` diagnostics | Includes forced `noUncheckedIndexedAccess` + `exactOptionalPropertyTypes` (+24 vs default) | 2,375 |
