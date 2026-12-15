---
title: TypeScript Compiler
description: Use Home as a drop-in TypeScript compiler (home tsc), unified language server, and ahead-of-time native compiler.
---

# TypeScript Compiler

Home includes a full TypeScript front end inside the same `home` binary that builds `.home` programs. One tool checks, emits, serves, runs, and compiles TypeScript ahead of time — so mixed repositories avoid maintaining two separate toolchains.

## Drop-in `tsc` usage

`home tsc` reads your existing `tsconfig.json` and accepts standard `tsc` flags:

```bash
home tsc                 # type-check and emit from ./tsconfig.json
home tsc --noEmit        # type-check only
home tsc --watch         # incremental rebuilds on change
home tsc -b              # project references / build mode
home tsc --init          # create a starter tsconfig.json
```

When invoked under the name `tsc` or `home-tsc`, `home` behaves directly as `tsc`:

```bash
ln -s "$(command -v home)" /usr/local/bin/tsc
```

Diagnostics match the reference compiler's `TSxxxx` codes, wording, and exit status, so existing CI matchers and editor integrations keep working unchanged:

```text
src/api.ts(12,7): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.
```

## JavaScript emit and AOT native builds

Home supports three output paths for TypeScript and JavaScript:

1. **Standard JS & `.d.ts` emit (`home tsc`)**: Emits JavaScript, `.d.ts` declaration files, and V3 source maps using a printer verified against Bun's Zig implementation.
2. **Whole-program AOT native binaries (`home compile --aot`)**: Compiles reachable JS/TS modules via Home's typed SSA AOT IR into native AArch64 or x86-64 binaries linked against zero-JIT `libhome-aot-rt`. Add `--trim` for minimal binaries (34 KB and 5.8 ms cold start on `ast_transform`).
3. **Pure-native zero-runtime subset (`home compile --pure-native`)**: Compiles statically typed TypeScript directly to standalone native executables linking only libc, with no JS runtime embedded.

```bash
home compile app.ts --aot --trim -o app
home compile math.ts --pure-native -o math
```

See [TypeScript AOT Specification](/docs/TS_AOT_SUBSET) for supported constructs and the `extern "js"` boundary.

## Editor support (`home lsp`)

```bash
home lsp --stdio
```

One language server handles `.home`, `.hm`, `.ts`, `.tsx`, `.js`, and `.jsx` files. It reads `tsconfig.json`, checks opened files and their imports using the same checker as `home tsc`, and routes **76 of ~80 LSP methods** (hover, completion, signature help, cross-file go-to-definition, references, rename, semantic tokens, inlay hints, code actions, call/type hierarchy, and diagnostics).

See [Editor & CLI Tooling](/docs/features/tooling) for the full method list and current gaps.

## Parity and performance

Home measures TypeScript compatibility directly against the upstream TypeScript conformance corpus and pinned `tsc` / native TypeScript 7 (`tsgo`) baselines:

| Check | Current result | Details |
|---|---|---|
| Upstream conformance corpus (coarse) | **3,748 / 3,817 runnable (98.2%)** | [Test Suite Roadmap](/docs/COMPATIBILITY_STATUS) |
| CLI & checker parity vs `tsc` and `tsgo` | **30 / 30 suites (100%)** | `scripts/run-ts-cli-compat.py` |
| Diagnostic codes emitted | **1,620 / 2,079** (0 reachable targets left) | [Diagnostic Reachability](/docs/TS_DIAGNOSTIC_REACHABILITY) |
| Type-checking speed vs native `tsc` 7.1.1-rc | **2.00× faster startup**; faster on **16 / 20** workloads | [Benchmarks](/docs/TS_PERFORMANCE) |

Notes on diagnostic codes: the remaining ~455 catalog entries are dead in the reference compiler (superseded wording it never emits), plus 4 gated on unwired subsystems.

## Related

- [Benchmarks & Performance](/docs/TS_PERFORMANCE) — simple summary plus full 5-compiler matrix
- [TypeScript Parity](/docs/PARITY-TYPESCRIPT) — feature-by-feature table
- [TypeScript AOT](/docs/TS_AOT_SUBSET) — ahead-of-time native compilation
- [TypeScript Migration](/docs/use-cases/typescript-migration) — adopting Home incrementally
- [Capability Matrix](/docs/CAPABILITY_MATRIX) — overall compiler status
