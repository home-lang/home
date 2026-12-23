---
title: Documentation
description: Guides, feature references, benchmarks, and parity status for the Home programming language and TypeScript toolchain.
---

# Documentation

Home is a native systems programming language paired with a drop-in TypeScript compiler, a whole-program JS/TS AOT compiler, a unified runtime, and a WebAssembly backend — all in one binary.

New here? Start with [Getting Started](/docs/guide/getting-started) or pick a path below.

| If you want to… | Start here |
|---|---|
| Install Home and compile your first program | [Getting Started](/docs/guide/getting-started) |
| Drop `home tsc` into an existing TypeScript repo | [TypeScript Compiler](/docs/features/typescript) |
| Compile TypeScript or JS to small native binaries | [TypeScript AOT](/docs/TS_AOT_SUBSET) |
| Try Home in the browser via WebAssembly | [Web Playground](/docs/playground) |
| See verified speed & compatibility numbers | [Benchmarks](/docs/TS_PERFORMANCE) · [Parity Status](/docs/PARITY-STATUS) |
| Check what is stable vs maturing | [Capability Matrix](/docs/CAPABILITY_MATRIX) |

## Language guide

Read these in order to learn `.home` syntax and idioms:

1. [Getting Started](/docs/guide/getting-started) — install Home and build your first binary.
2. [Variables](/docs/guide/variables) — bindings, mutability, constants, and types.
3. [Control Flow](/docs/guide/control-flow) — `if`, loops, ranges, and expressions.
4. [Functions](/docs/guide/functions) — parameters, defaults, return types, and closures.
5. [Structs & Enums](/docs/guide/structs-enums) — modeling data cleanly.
6. [Traits](/docs/guide/traits) — shared behavior without inheritance.

## Core features

- [Pattern Matching](/docs/features/pattern-matching) — exhaustive `match` with guards, ranges, and destructuring.
- [Type System](/docs/features/type-system) — inference, unions, null safety (`?.`, `?:`, `??`), and `Result` types.
- [Generics](/docs/features/generics) — monomorphized generic types and functions with trait bounds.
- [Macros](/docs/features/macros) — hygienic macros over the real AST.
- [FFI](/docs/features/ffi) — calling C libraries without a binding generator.

## Systems & performance

- [Memory Model](/docs/advanced/memory) — ownership and borrowing with no garbage collector.
- [Comptime](/docs/advanced/comptime) — running real Home code during compilation.
- [Async & Concurrency](/docs/advanced/async) — `async`/`await`, tasks, and channels.
- [Error Handling](/docs/advanced/error-handling) — `Result<T, E>` and `?` propagation.
- [Performance](/docs/advanced/performance) & [Metaprogramming](/docs/advanced/metaprogramming).
- [Kernel Features](https://github.com/home-lang/home-os/blob/main/docs/KERNEL_FEATURES.md) & [Kernel Architecture](/docs/KERNEL_ARCHITECTURE) — freestanding OS targets.

## TypeScript, AOT & toolchain

- [TypeScript Compiler](/docs/features/typescript) — `home tsc` checking, emit, watch mode, and `-b` builds.
- [TypeScript AOT](/docs/TS_AOT_SUBSET) — whole-program `--aot` and zero-runtime `--pure-native` native compilation.
- [Web Playground (WASM)](/docs/playground) — `wasm32-wasi` backend and browser compiler.
- [Editor & CLI Tooling](/docs/features/tooling) — `home lsp --stdio`, `home fmt`, `home fix`, `home test`, `home docs`.
- [DX Commands](/docs/DX_COMMANDS) & [Configuration](/docs/CONFIGURATION) — CLI and `home.toml` reference.
- [Package Management](/docs/PACKAGE-MANAGEMENT) & [Pantry](/docs/PANTRY) — dependencies and pinned toolchains.
- [Testing Matchers](/docs/MATCHERS_REFERENCE) — assertions in `home test`.

## Language reference

Deep-dive pages on individual language mechanics:

- [Type Inference](/docs/TYPE_INFERENCE) · [Traits](/docs/TRAITS) · [Closures](/docs/CLOSURES)
- [Default Parameters](/docs/DEFAULT_PARAMETERS) · [Named Parameters](/docs/NAMED_PARAMETERS) · [Variadic Functions](/docs/VARIADIC_FUNCTIONS)
- [Struct Literals](/docs/STRUCT_LITERALS) · [Array Comprehensions](/docs/ARRAY_COMPREHENSIONS) · [Splat Operators](/docs/SPLAT_OPERATORS)
- [Operator Overloading](/docs/OPERATOR_OVERLOADING) · [Multiple Dispatch](/docs/MULTIPLE_DISPATCH)
- [Home Declarations (`.d.hm`)](/docs/HOME_DECLARATIONS) · [Error Messages](/docs/ERROR_MESSAGES)

## Standard library

- [Standard Library Overview](/docs/reference/stdlib) — stable surfaces and experimental modules.
- [Stdlib Modules](/docs/STDLIB-MODULES) — full module inventory.
- [Basics Module](/docs/BASICS_MODULE_GUIDE) — core Zig module conventions.
- [Typed ORM Guide](/docs/TYPED_ORM_GUIDE) — database access end to end.

## Use cases

- [Systems Programming](/docs/use-cases/systems)
- [Game Development](/docs/use-cases/games)
- [Operating Systems](/docs/use-cases/operating-systems)
- [Web Services](/docs/use-cases/web-services)
- [CLI Tools](/docs/use-cases/cli-tools)
- [TypeScript Migration](/docs/use-cases/typescript-migration)

## Benchmarks, status & parity

- [Benchmarks & Performance](/docs/TS_PERFORMANCE) — simple summary plus full 5-compiler matrix and archives.
- [Parity Status](/docs/PARITY-STATUS) — headline numbers and reproduction commands.
- [Capability Matrix](/docs/CAPABILITY_MATRIX) — every feature marked stable, maturing, or planned.
- [TypeScript Parity](/docs/PARITY-TYPESCRIPT) · [Node.js Parity](/docs/PARITY-NODE) · [Bun Parity](/docs/PARITY-BUN) · [Test Suite Roadmap](/docs/COMPATIBILITY_STATUS)
- [Diagnostic Codes](/docs/TS_DIAGNOSTIC_CODE_STATUS) · [Diagnostic Reachability](/docs/TS_DIAGNOSTIC_REACHABILITY)

## Compiler internals

- [Architecture](/docs/ARCHITECTURE) · [Compiler Pipeline](/docs/COMPILER_PIPELINE) · [Monorepo Structure](/docs/MONOREPO-STRUCTURE)
- [Technical Decisions](/docs/DECISIONS) · [Native Runtime Bindings](/docs/NATIVE_RUNTIME_BINDINGS)
- [Security Policy](/docs/SECURITY) · [Security Hardening](/docs/LANGUAGE_SECURITY_HARDENING)
