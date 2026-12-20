<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./.github/art/banner-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="./.github/art/banner-light.svg" />
    <img src="./.github/art/banner.jpg" alt="Home — Systems code that reads like TypeScript" width="100%" />
  </picture>
</p>

<p align="center">
  A systems programming language with native binaries and no garbage collector,<br />
  plus a drop-in TypeScript compiler, JS/TS AOT compiler, runtime, and WebAssembly backend — in one binary.
</p>

<p align="center">
  <a href="https://home-lang.org">Website</a> ·
  <a href="https://home-lang.org/docs">Docs</a> ·
  <a href="https://home-lang.org/docs/guide/getting-started">Getting Started</a> ·
  <a href="https://home-lang.org/docs/playground">Web Playground</a> ·
  <a href="https://home-lang.org/docs/PARITY-STATUS">Parity Status</a> ·
  <a href="docs/docs/TS_PERFORMANCE.md">Benchmarks</a> ·
  <a href="./CHANGELOG.md">Changelog</a>
</p>

---

Home builds four capabilities into a single Zig binary:

- **Native systems language (`.home` / `.hm`)**: Compiles directly to native x86-64 and AArch64 executables with ownership and borrowing, zero garbage collector, cross-compilation, and freestanding kernel targets.
- **Drop-in TypeScript compiler (`home tsc`)**: Reads your existing `tsconfig.json`, accepts `tsc` flags, and prints matching `TSxxxx` diagnostics and exit codes. Symlink `home` as `tsc` for existing scripts.
- **Whole-program JS/TS AOT compiler (`home compile --aot`)**: Compiles TypeScript and JavaScript ahead of time into small, fast native binaries with no JIT warmup, plus a `--pure-native` zero-runtime subset.
- **Unified toolchain, runtime, and WebAssembly**: Ships `home run`, `home test`, `home lsp --stdio` (for both `.home` and TS/JS), `home fmt`, `home fix`, Pantry package management, and a `wasm32-wasi` browser compiler.

> **Status:** Active development. The lexer, parser, type inference, TypeScript checker, interpreter, and WebAssembly playground work today. Native `.home` codegen, whole-program JS/TS AOT, and the Bun/Node-compatible runtime are maturing rapidly. See [Project status](#project-status) and the [Capability matrix](https://home-lang.org/docs/CAPABILITY_MATRIX).

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/home-lang/home/main/install.sh | bash
```

Supports macOS (Apple Silicon and Intel), Linux (x64 and arm64), and Windows (x64 and arm64 via Git Bash or WSL). Set `HOME_VERSION`, `HOME_INSTALL_DIR`, or `HOME_BIN_DIR` to customize the install.

## Quick start

### Compile a `.home` program

```home
// hello.home
fn main() {
  print("Hello, Home!")
}
```

```bash
home build hello.home    # native executable (x86_64 or aarch64)
./hello                  # Hello, Home!

home run hello.home      # run directly
home check hello.home    # type-check without building
```

### Drop in for `tsc`

```diff
- npx tsc -p tsconfig.json --noEmit
+ home tsc -p tsconfig.json --noEmit
```

```bash
home tsc                 # type-check and emit from ./tsconfig.json
home tsc --noEmit        # type-check only with matching TSxxxx diagnostics
home tsc --watch         # incremental rebuilds on change
home tsc -b              # project references / build mode
home lsp --stdio         # one language server for TypeScript and .home

# Optional: symlink as a literal drop-in for scripts that invoke `tsc`
ln -s "$(command -v home)" /usr/local/bin/tsc
```

### Compile or run TypeScript and JavaScript

```bash
home run server.ts                       # run TS/JS on Home's unified runtime
home compile app.ts --aot --trim -o app  # ahead-of-time native binary
home compile math.ts --pure-native       # zero-runtime standalone native binary
home build hello.home --target=aarch64-linux
home build kernel.home --kernel --target=aarch64-freestanding --emit=obj
```

## Benchmarks

Simple, reproducible medians measured on an Apple M3 Pro (macOS arm64). Lower is better.

### TypeScript type-checking (Home vs `tsc` 7.1)

15-run interleaved medians after 3 warmups on identical strict `--noEmit` projects from [`bench/vs_tsgo`](bench/vs_tsgo), comparing a Release `home-tsc` build against native TypeScript `7.1.1-rc` (`tsc`) on Apple M3 Pro (2026-12-15). Both compilers pass pre-timing admission checks cleanly.

| Workload | `tsc` 7.1.1-rc | `home tsc` | Home vs `tsc` 7.1 |
|---|---:|---:|---:|
| Startup (1 small file) | 9.8 ms | **4.9 ms** | **2.00× faster** |
| 256 independent files | 33.4 ms | **25.2 ms** | **1.33× faster** |
| 64 modules through 8 barrels | 11.8 ms | **9.0 ms** | **1.31× faster** |
| 2,048 type-predicate families | 311.8 ms | **244.5 ms** | **1.28× faster** |
| 256 variadic tuple families | 37.5 ms | **29.6 ms** | **1.27× faster** |
| Null-safe access (256 families) | 29.3 ms | **24.9 ms** | **1.17× faster** |
| 256 generic call groups | 22.8 ms | **19.5 ms** | **1.17× faster** |
| Deep conditional & mapped types | 22.1 ms | **19.4 ms** | **1.14× faster** |

Across all 20 workloads, Home is faster than native `tsc` 7.1.1-rc on **16 of 20** (up to 2.00× faster) and within 1.04×–1.19× on the remaining 4 (`commonjs_graph`, `checkjs_jsdoc`, `interface_composition`, `class_hierarchy`). All 20 workloads, historical `tsc` 6.0.3 / 5-compiler matrices, and reproduction steps live in [TypeScript performance](docs/docs/TS_PERFORMANCE.md).

### JS/TS ahead-of-time compilation (`home compile --aot --trim`)

5-run medians on `ast_transform` (6 rounds × depth-13 AST, 98,298 object nodes, byte-identical checksums across all variants) from [`bench/aot`](bench/aot/README.md):

| Variant | Cold start (p50) | Memory footprint | Binary size |
|---|---:|---:|---:|
| **`home compile --aot --trim`** | **5.7 ms** | **3.7 MiB** | **34 KB** |
| `bun run` | 16.2 ms | 11.3 MiB | — |
| `node` | 67.1 ms | 41.8 MiB | — |
| `home build --compile --bytecode` (legacy) | 108.6 ms | 73.9 MiB | 32.9 MiB |

Compared to legacy bytecode bundles, AOT cuts cold start by 19× (p50 **5.65 ms**, p95 **5.93 ms**), memory footprint by 95%, and binary size by 99.9%. Compiled HTTP server (**24.0 ms** cold start, **8,232–8,606 req/s**, **44.8 MB** peak RSS) and compute kernel suites are tracked separately in [`bench/server`](bench/server/README.md) and [`bench/compute`](bench/compute/README.md).

## Features

### Language

| Feature | Summary | Docs |
|---|---|---|
| **Type system & inference** | Static types, local inference, unions, null-safety (`?.`, `?:`, `??`, `?[]`), and `Result<T, E>` with `?` propagation | [Type system](https://home-lang.org/docs/features/type-system) |
| **Pattern matching** | Exhaustive `match` over enums, tuples, structs, and ranges with guards and destructuring | [Pattern matching](https://home-lang.org/docs/features/pattern-matching) |
| **Structs, enums & traits** | Value types, tagged unions, traits, `impl` blocks, operator overloading, and multiple dispatch | [Structs & enums](https://home-lang.org/docs/guide/structs-enums) · [Traits](https://home-lang.org/docs/guide/traits) |
| **Generics** | Monomorphized generic functions and types with trait bounds | [Generics](https://home-lang.org/docs/features/generics) |
| **Functions & ergonomics** | Closures, default and named parameters, variadic functions, array comprehensions, splat operators, and `{}` string interpolation | [Functions](https://home-lang.org/docs/guide/functions) |
| **Compile-time execution** | `comptime` runs real Home code during compilation alongside hygienic AST macros | [Comptime](https://home-lang.org/docs/advanced/comptime) · [Macros](https://home-lang.org/docs/features/macros) |

### Systems, targets & runtime

| Feature | Summary | Docs |
|---|---|---|
| **Ownership & borrowing** | Compile-time memory safety with no garbage collector pauses and no runtime shipped beside `.home` binaries | [Memory model](https://home-lang.org/docs/advanced/memory) |
| **Concurrency** | `async`/`await`, tasks, channels, and experimental OS threading | [Async](https://home-lang.org/docs/advanced/async) |
| **Native & freestanding targets** | Direct x86-64 and AArch64 codegen, cross-compilation (`--target`), and freestanding OS kernel mode (`--kernel --emit=asm\|obj`) | [Operating systems](https://home-lang.org/docs/use-cases/operating-systems) · [Kernel features](https://github.com/home-lang/home-os/blob/main/docs/KERNEL_FEATURES.md) |
| **C FFI** | Call C libraries directly without a separate binding generator | [FFI](https://home-lang.org/docs/features/ffi) |
| **TypeScript compiler (`home tsc`)** | Full TS/JS parser, binder, checker, JS/`.d.ts`/source-map emitter, watch mode, and `-b` project references | [TypeScript compiler](https://home-lang.org/docs/features/typescript) |
| **JS/TS AOT compiler** | Whole-program typed SSA AOT (`--aot`, NEON SIMD, FP regalloc, zero-JIT `libhome-aot-rt`) and zero-runtime `--pure-native` subset | [TypeScript AOT](https://home-lang.org/docs/TS_AOT_SUBSET) |
| **JS/TS runtime** | Unified `zig-js`/JSC runtime for `home run`, `home eval`, and `home test` with growing `node:*` and `Bun.*` coverage | [Bun parity](https://home-lang.org/docs/PARITY-BUN) · [Node.js parity](https://home-lang.org/docs/PARITY-NODE) |
| **WebAssembly & playground** | Pure Zig `wasm32-wasi` backend and ~358 KiB browser compiler with live WAT, AST, and shareable URLs | [Web playground](https://home-lang.org/docs/playground) |
| **Standard library** | HTTP server, typed ORM/database, JSON, filesystem, crypto, compression, audio, and graphics packages | [Standard library](https://home-lang.org/docs/reference/stdlib) |

### Developer tooling

All tools ship inside the same `home` binary:

- **Language server**: `home lsp --stdio` serves both `.home` and TypeScript/JavaScript with 76 of ~80 LSP methods routed.
- **Daily workflow**: `home dev`, `home check`, `home test`, `home fmt`, `home fix`, and `home explain <code>`.
- **API inspection**: `home symbols`, `home docs`, `home api-diff` (on `.d.hm` declarations), and `home size`.
- **Packages**: Integrated [Pantry](https://home-lang.org/docs/PANTRY) toolchain and package management (`home pkg`).

See [Editor & CLI tooling](https://home-lang.org/docs/features/tooling) and [DX commands](https://home-lang.org/docs/DX_COMMANDS).

## Language tour

### Variables, control flow, and functions

```home
let name = "Alice"           // immutable by default
let mut counter = 0          // mutable
const PI = 3.14159           // compile-time constant

fn add(a: int, b: int): int {
  return a + b
}

fn greet(who: string = "World") {
  print("Hello, {who}!")
}

for (i in 0..5) {
  counter = counter + i
}
```

### Structs, enums, and exhaustive pattern matching

```home
struct User {
  id: i64
  name: string
}

enum Color {
  Red,
  Green,
  Custom(r: int, g: int, b: int)
}

let label = match color {
  Color.Red => "red",
  Color.Green => "green",
  Color.Custom(r, g, b) => "rgb({r}, {g}, {b})"
}
```

### Null safety and errors as values

```home
let display = user?.name ?: "Anonymous"
let first = items?[0]

fn read_config(path: string): Result<string, Error> {
  let file = fs.open(path)?
  return Ok(file.read_all())
}

match read_config("home.toml") {
  Ok(text) => process(text),
  Err(err) => print("Failed: {err}")
}
```

### Generics and `comptime`

```home
struct Stack<T> {
  items: []T

  fn push(self, item: T) { self.items.append(item) }
  fn pop(self): Option<T> { return self.items.pop() }
}

comptime fn factorial(n: int): int {
  if (n <= 1) { return 1 }
  return n * factorial(n - 1)
}

const FACT_10 = factorial(10)
```

### HTTP server

```home
import http { Server, Response }

fn main() {
  let server = Server.bind(":3000")

  server.get("/users/:id", fn(req): Response {
    return Response.json({ id: req.param("id") })
  })

  server.listen()
}
```

## Project status

Conservative by design: every figure comes from a repository harness and is refreshed with `scripts/measure-parity.sh`.

| Area | Status | Details |
|---|---|---|
| Lexer, parser, type inference | Usable today | [Capability matrix](https://home-lang.org/docs/CAPABILITY_MATRIX) |
| TypeScript checking (`home tsc`) | 3,748 / 3,817 runnable conformance cases (98.2%); 30 / 30 CLI & checker suites; 1,620 / 2,079 codes (0 reachable left) | [Parity status](https://home-lang.org/docs/PARITY-STATUS) · [TypeScript parity](https://home-lang.org/docs/PARITY-TYPESCRIPT) |
| Language server (`home lsp`) | 76 / ~80 LSP methods routed for TS/JS and `.home` | [Tooling](https://home-lang.org/docs/features/tooling) |
| Native `.home` & JS/TS AOT codegen | Maturing (x86-64, AArch64, Mach-O, ELF, `--kernel`, `--aot`, `--pure-native`) | [TypeScript AOT](https://home-lang.org/docs/TS_AOT_SUBSET) |
| WebAssembly & browser playground | Usable today (~358 KiB `home-compiler.wasm`, `wasm32-wasi`) | [Web playground](https://home-lang.org/docs/playground) |
| Bun & Node.js runtime | Maturing (24 / 47 `node:*` modules callable; 552 / 1,193 Bun files integrated) | [Bun parity](https://home-lang.org/docs/PARITY-BUN) · [Node.js parity](https://home-lang.org/docs/PARITY-NODE) |
| Compiler test suite | ~8,415 tests | [Parity status](https://home-lang.org/docs/PARITY-STATUS) |

## Build from source

Home uses a Pantry-pinned Zig toolchain with no global compiler install required:

```bash
git clone https://github.com/home-lang/home.git
cd home
pantry install
./pantry/.bin/zig build

./zig-out/bin/home build examples/fibonacci.home
./examples/fibonacci
```

Common commands:

| Command | Description |
|---|---|
| `./pantry/.bin/zig build` | Build the unified `home` binary |
| `./pantry/.bin/zig build test` | Run the compiler unit-test suite |
| `./pantry/.bin/zig build examples` | Build and run native example programs |
| `bun run build:playground` | Build the ~358 KiB WebAssembly browser compiler |
| `bun run build:docs` | Build the documentation site and OG cards |
| `scripts/measure-parity.sh --diff` | Check published parity numbers against the tree |

## Repository layout

```text
home/
├── src/main.zig      # Unified CLI entry point
├── packages/         # 130+ Zig packages (compiler, ts_*, ts_aot, lsp, runtime, stdlib)
├── playground/       # Client-side WebAssembly playground
├── bench/            # Benchmarks (vs_tsgo, aot, compute, server)
├── docs/             # Documentation site (home-lang.org)
├── examples/         # Example .home and TypeScript programs
└── tests/            # Integration and compatibility tests
```

See [Monorepo structure](https://home-lang.org/docs/MONOREPO-STRUCTURE) and [Architecture](https://home-lang.org/docs/ARCHITECTURE).

## Contributing & License

Contributions welcome — see [CONTRIBUTING.md](./.github/CONTRIBUTING.md).
Released under the MIT License — see [LICENSE](./LICENSE).
