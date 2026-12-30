---
name: home
description: Write, check, verify, lint, test, and build Home (.home/.hm) and sound TypeScript (home.sound) code, or work on the Home compiler. Use when touching .home/.hm files, home.toml, pantry.json, contracts (requires/ensures), or Home compiler packages.
---

# Home Coding & Verification Guide

Home is a unified Zig compiler and runtime supporting native `.home` / `.hm` programs, drop-in TypeScript (`home tsc` + `home.sound`), JS/TS AOT (`home compile --aot`), and freestanding OS kernels (`--kernel`).

## Core Workflow

1. **Explore before writing:**
   - `home map <dir-or-file> --sig` — inspect signatures and declarations without reading entire files.
   - `home show --sig <Symbol>...` — inspect one or more definitions (and `--callers` for references).
   - `home guide [topic|list]` — read offline version-matched reference topics (`language`, `ownership`, `contracts`, `sound-ts`, `stdlib`, `traps`).
2. **Inner loop:**
   - `home check <file.home>` (or `home check --json <file.home>` for structured diagnostics).
   - `home verify [--only <prefix>] [--format=json] [--emit-axioms] <file.home>` for contract verification.
   - `home test <path>` for unit and property tests.
   - `home lint [--fix] [--dead] [--reporter=json|compact|stylish] <path>` (powered by Pickier).
3. **Build & profile:**
   - `home build <file.home>` (`--target=...`, `--kernel`, `--self-profile`).
   - `home run <file.home>` (interpreter) or `home run <file.ts>` (JS/TS runtime).
   - `home tsc --noEmit` / `home tsc --home-sound` for TypeScript checking.

## Idiomatic `.home` ("Write this / Not that")

| Write | Avoid |
|---|---|
| `let x = 1` (immutable by default); `let mut y = 0` | Mutating an immutable `let` binding |
| `requires index < items.len` / `ensures \|r\| r >= 0` | Unchecked index assumptions or silent panics |
| `type Percent = u64 where self <= 100` | Raw untyped integers for bounded domain invariants |
| `errdefer cleanup()` + `defer close(fd)` | Leaking handles on `?` early returns |
| `Result<T, E>` with `?`, `?.`, `?:`, `??` | Swallowing errors silently (`catch {}`) |
| `linear struct Handle { ... }` for must-close resources | Relying on callers to remember manual `.close()` |
| `fn f() needs { Fs } { ... }` + `provide { MemFs } { ... }` | Hardcoding ambient filesystem/clock calls in testable logic |
| `@budget(max_heap_allocs: 0)` on test wrappers | Unverified "zero-allocation" claims in hot paths |
| `bunx --bun pickier .` / `home lint` | Invoking `eslint` directly |

## Anti-Gaming & Verification Rules (RFC 0002)

- **Never game verification:** Never weaken `ensures`, strengthen public `requires`, add `unsafe`/`extern` axioms, disable `home.sound`, or add assertless tests to turn a check green. Report open obligations (`HM9101`–`HM9105`) and their blockers directly.
- **Inspect axioms:** Use `--emit-axioms` to audit every `unsafe fn`, `extern fn`, `unsafe` block, inline `asm`, and unproved contract in `*.verdict.axioms`.
- **Keep dev loops distinct from verdicts:** Filtered runs (`--only <prefix>`) and cached incremental runs are fast dev loops, never final verification verdicts.
- **Allocator debugging:** Set `HOME_RT_SCRUB=1` (`0xDD` poison), `HOME_RT_NOCACHE=1`, or `HOME_RT_GUARD=1` when debugging native memory bugs.
- **Cache management:** Default cache lives in `~/.cache/home` (`HOME_CACHE_DIR`); run `home cache prune [--max-gb N] [--dry-run]` to reclaim space.

## Working on the Home Compiler Repository

- Read `AGENTS.md`, `docs/docs/INVARIANTS.md`, `docs/docs/DECISIONS.md`, and `docs/docs/rfcs/0002-contracts-and-proof-verification.md` + `0003-blood-lessons-and-roadmap.md`.
- Always bound Zig builds (`./pantry/.bin/zig build -j2`), check host memory before heavy runs, and lint JS/TS/MD/JSON changes with `bunx --bun pickier .`.
- Use conventional commit messages (`feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`).
