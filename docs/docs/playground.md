---
title: Web Playground (WebAssembly)
description: Compile and run Home programs directly in the browser using the wasm32-freestanding Home compiler and WASI execution runtime.
---

# Web Playground (WebAssembly)

Home's lexer, parser, and WebAssembly (`wasm32-wasi`) backend compile cleanly to a standalone zero-import `wasm32-freestanding` binary (`home-compiler.wasm`, ~358 KiB in `ReleaseSmall`). The browser playground compiles Home code entirely client-side and executes the generated WASI module in `WebAssembly.instantiate` with stdout captured through `wasi_snapshot_preview1.fd_write`.

## Building and Running Locally

```bash
# Build the wasm32-freestanding Home compiler (~358 KiB)
bun run build:playground

# Run the automated end-to-end WASM playground tests
bun run test:playground

# Serve the static playground locally
bunx serve playground
```

## Architecture

- **WASM Backend (`packages/codegen/src/wasm.zig`)**: Pure Zig WebAssembly 1.0 + WASI preview1 binary and WAT emitter supporting functions, recursion, `i64` arithmetic/bitwise/comparison/boolean expressions, `let` locals and assignments, `if`/`else`, `while`, `for` ranges (`..` and `..=`), `break`/`continue`, `return`, `assert`, `print`/`println`, and `${...}` string interpolation.
- **Browser Compiler Entry (`packages/playground/src/playground_wasm.zig`)**: Freestanding `wasm32-freestanding` module exporting `alloc`, `free`, `compile_home`, `get_wasm_ptr/len`, `get_wat_ptr/len`, `get_ast_ptr/len`, and `get_error_ptr/len` backed by a resettable `ArenaAllocator` on `std.heap.wasm_allocator`.
- **Static Playground (`playground/index.html`, `playground/home-playground.mjs`, `playground/examples.mjs`)**: Client-side UI with example selector, Output/WAT/AST/WASM Hex views, compile/run timing, and `#code=<base64url>` shareable URLs.
