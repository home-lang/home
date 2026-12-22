# Claude Code Guidelines

## About

Home is a modern programming language for systems, apps, and games that combines the speed of Zig, the safety of Rust, and the joy of TypeScript. The compiler is built with Zig and produces native x64 code, with features including pattern matching, generics, async/await, comptime evaluation, null safety operators, and error handling via Result types. Source files use `.home` or `.hm` extensions, and the project includes a lexer, parser, type system with inference, and a standard library with HTTP server and database modules.

## Bun parity (TS→JS transpiler / runtime)

- Home maintains Bun's engine for them (they moved to Rust). The **source of truth is Bun's official Zig at `~/Code/bun`** — when implementing TS→JS lowering or runtime parity, READ the corresponding Bun code (e.g. `src/js_printer/js_printer.zig`, `src/js_parser/`, `src/ast/`) and mirror its shape rather than reinventing or guessing. The TS→JS printer lives in `packages/ts_emit/src/js_emit.zig`.
- Diagnostic parity (`TSxxxx`) is checked against the pinned typescript-go source at `_submodules/typescript-go`; TS→JS *emit* parity is checked against Bun.

## TypeScript diagnostic parity

- When emitting `TSxxxx` diagnostic codes for parity, **only implement codes in the REACHABLE set** — codes the reference compiler (typescript-go) actually emits. About half the `catalog-only` rows in `docs/TS_DIAGNOSTIC_CODE_STATUS.md` are **dead** (obsolete/superseded wording tsgo never produces, e.g. TS6015→TS6705); emitting those is anti-parity, not progress.
- Pick work from `docs/TS_DIAGNOSTIC_REACHABILITY.md` (regenerate with `node scripts/gen-ts-reachability.mjs`). Do not chase dead codes to inflate the ledger.

## Contracts, soundness & proof verification

- Read `docs/docs/rfcs/0002-contracts-and-proof-verification.md` (capturing lessons from Anthropic's Rattle), `skills/home-verify/SKILL.md` (operational verification loop), `docs/docs/SOUND_MODE.md`, and `docs/docs/rfcs/0001-sound-machine-types.md` before designing or modifying contracts, static verification, soundness rules, borrow checking, or check-eliminating optimizations.
- **Current state**: `.home` `requires`/`ensures` and `while` `invariant`/`decreases` clauses are parsed, type/purity-checked, enforced at runtime in `packages/interpreter`, statically verified with `HM91xx` open-goal diagnostics and proof-driven x86-64 check elimination (`packages/types/src/contract_verifier.zig`, `home verify`), independently rechecked by `packages/types/src/proof_cert.zig`, and audited via `*.verdict.axioms` (`packages/types/src/axioms.zig`).
- **Design rules**:
  - Keep specifications/contracts cleanly separated from implementation bodies; treat function contracts as opaque interfaces so callers rely on signatures/contracts rather than bodies.
  - Keep the Trusted Computing Base (TCB) small and explicit: prefer untrusted analysis/proof generators checked by a small verifier, and surface every unproved assumption (`unsafe`, `extern`/FFI, `home.sound` escape hatches, `--unproved` builds) in an explicit axiom ledger rather than silently passing.
  - Never game verification: never earn a pass by weakening `ensures`, strengthening `requires`, adding `unsafe`/FFI axioms, disabling `home.sound`, or skipping checks unless explicitly requested — report open obligations and their blockers directly.
  - Treat incremental/cached runs and `--unproved` builds as fast dev loops, never as authoritative verification verdicts.

## Linting

- Use **pickier** for linting — never use eslint directly
- Run `bunx --bun pickier .` to lint, `bunx --bun pickier . --fix` to auto-fix
- When fixing unused variable warnings, prefer `// eslint-disable-next-line` comments over prefixing with `_`

## Frontend

- Use **stx** for templating — never write vanilla JS (`var`, `document.*`, `window.*`) in stx templates
- Use **crosswind** as the default CSS framework which enables standard Tailwind-like utility classes
- stx `<script>` tags should only contain stx-compatible code (signals, composables, directives)

## Dependencies

- **buddy-bot** handles dependency updates — not renovatebot
- **better-dx** provides shared dev tooling as peer dependencies — do not install its peers (e.g., `typescript`, `pickier`, `bun-plugin-dtsx`) separately if `better-dx` is already in `package.json`
- If `better-dx` is in `package.json`, ensure `bunfig.toml` includes `linker = "hoisted"`

## Commits

- Use conventional commit messages (e.g., `fix:`, `feat:`, `chore:`)
