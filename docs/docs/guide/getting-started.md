---
title: Getting Started
description: Install Home in one command or build from source, then compile your first .home binary and run home tsc on TypeScript.
---

# Getting Started

Get Home installed and run your first native program or TypeScript check in under five minutes.

## 1. Install Home

Install the latest release binary (macOS, Linux, or Windows via Git Bash / WSL):

```bash
curl -fsSL https://raw.githubusercontent.com/home-lang/home/main/install.sh | bash
```

Verify it is on your `PATH`:

```bash
home --version
```

### Building from source instead

Home pins its own Zig toolchain through Pantry, so nothing needs to be installed globally:

```bash
git clone https://github.com/home-lang/home.git
cd home
pantry install
./pantry/.bin/zig build
./zig-out/bin/home --version
```

## 2. Write and compile a `.home` program

Source files use `.home` (or `.hm` for short). Create `hello.home`:

```home
// hello.home
fn main() {
  let name = "Home"
  print("Hello, {name}!")
}
```

Compile it to a native executable and run it:

```bash
home build hello.home
./hello
# Hello, Home!
```

Or run it directly without writing a binary to disk:

```bash
home run hello.home
```

### A slightly bigger example

```home
// fibonacci.home
fn fib(n: int): int {
  if (n <= 1) { return n }
  return fib(n - 1) + fib(n - 2)
}

fn main() {
  let result = fib(10)
  print("fib(10) = {result}")
}
```

```bash
home build fibonacci.home && ./fibonacci
# fib(10) = 55
```

## 3. Use Home on an existing TypeScript project

The same `home` binary includes a drop-in TypeScript compiler, runtime, and ahead-of-time native compiler:

```bash
# Type-check with your existing tsconfig.json
home tsc --noEmit

# Watch for changes
home tsc --watch

# Run a TypeScript or JavaScript file directly
home run server.ts

# Compile TypeScript or JavaScript ahead of time to a small native binary
home compile app.ts --aot --trim -o app
```

To make existing scripts use Home automatically, symlink `home` as `tsc`:

```bash
ln -s "$(command -v home)" /usr/local/bin/tsc
```

## 4. Common commands

| Command | What it does |
|---|---|
| `home build main.home` | Compile to a native executable |
| `home build main.home --target=aarch64-linux` | Cross-compile to another target |
| `home run main.home` | Run directly (`.home`, `.ts`, or `.js`) |
| `home check src/` | Type-check without emitting |
| `home tsc --noEmit` | Type-check a TypeScript project |
| `home compile app.ts --aot --trim` | Ahead-of-time native JS/TS binary |
| `home test` | Run the test suite |
| `home fmt src/` | Format source files |
| `home lsp --stdio` | Start the language server for `.home` and TS/JS |

## Project layout

```text
my-project/
├── src/
│   ├── main.home       # Entry point
│   └── lib.home        # Shared code
├── tests/
│   └── main_test.home  # Tests
└── pantry.json         # Optional dependency manifest
```

## Next steps

- Learn the language in order: [Variables](/docs/guide/variables) → [Control Flow](/docs/guide/control-flow) → [Functions](/docs/guide/functions) → [Structs & Enums](/docs/guide/structs-enums)
- Explore [Pattern Matching](/docs/features/pattern-matching) and [Error Handling](/docs/advanced/error-handling)
- Read the [TypeScript Compiler](/docs/features/typescript) and [TypeScript AOT](/docs/TS_AOT_SUBSET) guides
- Try the [Web Playground](/docs/playground) or check [Capability Matrix](/docs/CAPABILITY_MATRIX) for what is stable today

## Troubleshooting

- **Pantry Zig not found**: Run `pantry install`, then verify with `./pantry/.bin/zig version`.
- **Permission denied when running a built binary**: Run `chmod +x ./hello`.
- **Questions or bugs**: Check [examples](https://github.com/home-lang/home/tree/main/examples), read [Architecture](/docs/ARCHITECTURE), or open an issue on [GitHub](https://github.com/home-lang/home/issues).
