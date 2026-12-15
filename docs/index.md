---
layout: home
title: Home Programming Language
description: Build native executables with no garbage collector, drop in for tsc, compile JS/TS ahead of time, and target WebAssembly from one binary.
hero:
  text: Systems code that reads like TypeScript
  tagline: Native binaries with no garbage collector. The same single binary checks, runs, and compiles your TypeScript ahead of time.
  announcement:
    tag: Parity
    text: See verified benchmarks and parity against tsc, Node, and Bun
    link: /docs/PARITY-STATUS
  actions:
    - theme: brand
      text: Start the guide
      link: /docs/guide/getting-started
    - theme: alt
      text: Web Playground
      link: /docs/playground
    - theme: alt
      text: GitHub
      link: https://github.com/home-lang/home
  code:
    - file: users.home
      lang: home
      content: |
        struct User {
          id: int,
          name: string,
        }

        async fn users(): Result<[]User, Error> {
          let res = await http.get("/api/users")?
          return await res.json()
        }

        async fn main() {
          match await users() {
            Ok(list) => print("{list.len()} users"),
            Err(e) => print("failed: {e}"),
          }
        }
    - file: server.ts
      lang: ts
      content: |
        // Plain TypeScript, checked and compiled by the same binary.
        import { readFile } from 'node:fs/promises'

        interface Config {
          host: string
          port: number
        }

        const raw = await readFile('home.json', 'utf8')
        const config: Config = JSON.parse(raw)

        console.log(`${config.host}:${config.port}`)
    - file: terminal
      lang: bash
      content: |
        # Native executable with no runtime shipped beside it
        home build src/main.home -o app

        # Drop-in TypeScript checking using your tsconfig.json
        home tsc --noEmit

        # Ahead-of-time native binary from TypeScript or JS
        home compile server.ts --aot --trim -o server
features:
  - title: One compiler, two languages
    span: 2
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 5h16v14H4z"/><path d="M8 10h4M10 10v5M14 15h3v-5h-3"/></svg>'
    details: Home compiles .home files and also parses, type-checks, and emits TypeScript. Mixed codebases run on one binary, one cache, and one language server.
    link: /docs/features/typescript
    linkText: How the TypeScript compiler works
  - title: Exhaustive pattern matching
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h5l3 5 3-5h5M4 17h5l3-5"/></svg>'
    details: Match over enums, tuples, structs, and ranges with guards and bindings. Missing a branch fails at compile time.
    link: /docs/features/pattern-matching
    linkText: See pattern matching
  - title: Memory without a collector
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="4" y="7" width="16" height="10" rx="2"/><path d="M8 7V5M12 7V5M16 7V5M8 19v-2M12 19v-2M16 19v-2"/></svg>'
    details: Ownership and borrowing settle lifetimes at compile time. Predictable latency, zero collector pauses, and freestanding kernel support.
    link: /docs/advanced/memory
    linkText: See the memory model
  - title: Compile time is just code
    span: 2
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="8"/><path d="M12 8v4l3 2"/></svg>'
    details: Comptime runs real Home during compilation alongside hygienic AST macros. Compute tables, specialize generics, and validate config before the binary exists.
    link: /docs/advanced/comptime
    linkText: See comptime
  - title: Whole-program JS/TS AOT and WebAssembly
    span: 2
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9l3 3-3 3M13 15h4"/></svg>'
    details: Compile TypeScript and JavaScript ahead of time into small native binaries with no JIT warmup, or target wasm32-wasi directly in the browser playground.
    link: /docs/TS_AOT_SUBSET
    linkText: Read the AOT specification
  - title: Bun and Node compatible runtime
    icon: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l8 4.5v9L12 21l-8-4.5v-9z"/><path d="M12 12l8-4.5M12 12v9M12 12L4 7.5"/></svg>'
    details: Run TypeScript and JavaScript through Home's unified runtime. 24 of 47 node modules and a growing Bun API surface are callable today.
    link: /docs/PARITY-BUN
    linkText: Follow the runtime port
---

<div class="hl">

<section class="hl-metrics">
  <div class="hl-metrics-grid">
    <div>
      <span class="hl-metric-value">3,748 / 3,817</span>
      <span class="hl-metric-label">TypeScript conformance runnable cases passing (98.2%)</span>
    </div>
    <div>
      <span class="hl-metric-value">30 / 30</span>
      <span class="hl-metric-label">TypeScript CLI &amp; checker parity suites vs tsc / tsgo</span>
    </div>
    <div>
      <span class="hl-metric-value">5.8 ms / 34 KB</span>
      <span class="hl-metric-label">JS/TS AOT cold start and binary size on ast_transform</span>
    </div>
    <div>
      <span class="hl-metric-value">76 / ~80</span>
      <span class="hl-metric-label">LSP methods routed for TypeScript and .home</span>
    </div>
  </div>
  <p class="hl-metrics-note">Every figure comes directly from the repository's parity and benchmark harnesses on pinned hardware. <a href="/docs/PARITY-STATUS">See how each number is produced</a>.</p>
</section>

<section class="hl-section">
  <div class="hl-inner">
    <h2 class="hl-title">Benchmarks at a glance</h2>
    <p class="hl-lead">Measured on an Apple M3 Pro (macOS arm64). Lower is better. Every compiler must pass correctness and error checks before timing starts.</p>
    <div class="hl-bench-grid">
      <div class="hl-bench-card">
        <h3>TypeScript type-checking (Home vs <code>tsc</code> 7.1)</h3>
        <p class="hl-bench-sub">15-run interleaved medians on strict <code>--noEmit</code> projects vs native TypeScript <code>7.1.1-rc</code>.</p>
        <table class="hl-bench-table">
          <thead>
            <tr>
              <th>Workload</th>
              <th class="num">tsc 7.1</th>
              <th class="num">Home</th>
              <th class="num">Home vs tsc</th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <td>Startup (1 small file)</td>
              <td class="num">9.8 ms</td>
              <td class="is-highlight num">4.9 ms</td>
              <td class="is-highlight num">2.00× faster</td>
            </tr>
            <tr>
              <td>256 independent files</td>
              <td class="num">33.4 ms</td>
              <td class="is-highlight num">25.2 ms</td>
              <td class="is-highlight num">1.33× faster</td>
            </tr>
            <tr>
              <td>64 modules (8 barrels)</td>
              <td class="num">11.8 ms</td>
              <td class="is-highlight num">9.0 ms</td>
              <td class="is-highlight num">1.31× faster</td>
            </tr>
            <tr>
              <td>2,048 type predicates</td>
              <td class="num">311.8 ms</td>
              <td class="is-highlight num">244.5 ms</td>
              <td class="is-highlight num">1.28× faster</td>
            </tr>
            <tr>
              <td>256 variadic tuples</td>
              <td class="num">37.5 ms</td>
              <td class="is-highlight num">29.6 ms</td>
              <td class="is-highlight num">1.27× faster</td>
            </tr>
            <tr>
              <td>Deep conditional types</td>
              <td class="num">22.1 ms</td>
              <td class="is-highlight num">19.4 ms</td>
              <td class="is-highlight num">1.14× faster</td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="hl-bench-card">
        <h3>JS/TS ahead-of-time build (<code>--aot --trim</code>)</h3>
        <p class="hl-bench-sub">5-run medians on <code>ast_transform</code> (98,298 AST nodes, byte-identical checksums).</p>
        <table class="hl-bench-table">
          <thead>
            <tr>
              <th>Variant</th>
              <th class="num">Cold start</th>
              <th class="num">Memory</th>
              <th class="num">Binary</th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <td><strong>Home AOT</strong></td>
              <td class="is-highlight num">5.8 ms</td>
              <td class="is-highlight num">3.7 MiB</td>
              <td class="is-highlight num">34 KB</td>
            </tr>
            <tr>
              <td>Bun run</td>
              <td class="num">14.8 ms</td>
              <td class="num">11.1 MiB</td>
              <td class="num">—</td>
            </tr>
            <tr>
              <td>Node.js</td>
              <td class="num">64.6 ms</td>
              <td class="num">41.6 MiB</td>
              <td class="num">—</td>
            </tr>
            <tr>
              <td>Legacy bytecode</td>
              <td class="num">261.5 ms</td>
              <td class="num">106.1 MiB</td>
              <td class="num">46.9 MiB</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    <a class="hl-status-link" href="/docs/TS_PERFORMANCE">Read the full methodology and 5-compiler matrix</a>
  </div>
</section>

<section class="hl-band">
  <div class="hl-band-grid">
    <div>
      <h2 class="hl-title">Your TypeScript already compiles here</h2>
      <p class="hl-lead">The same binary that builds <code>.home</code> files runs a full TypeScript front end, checked against the upstream conformance corpus.</p>
      <ul class="hl-band-points">
        <li><strong>Matching diagnostics.</strong> Same <code>TSxxxx</code> codes, wording, and exit status so existing CI matchers keep working.</li>
        <li><strong>One command, one config.</strong> <code>home tsc</code> reads the <code>tsconfig.json</code> already in your repo.</li>
        <li><strong>Drop-in by name.</strong> Symlink <code>home</code> as <code>tsc</code> for scripts that call <code>tsc</code> directly.</li>
      </ul>
    </div>
    <div class="hl-code">
      <div class="hl-code-head">existing TypeScript project</div>

```bash
# Point Home at the project you already have
cd my-typescript-app
home tsc --noEmit

# Same diagnostics, codes, and exit status
# error TS2345: Argument of type 'string' is not
# assignable to parameter of type 'number'.

# Incremental rebuilds while you edit
home tsc --watch
```

  </div>
  </div>
</section>

<section class="hl-section">
  <div class="hl-inner">
    <h2 class="hl-title">What you can build with Home</h2>
    <p class="hl-lead">Built for places where a heavy runtime gets in the way: tight frame budgets, freestanding binaries, fast CLIs, and mixed TypeScript repositories.</p>
    <div class="hl-cases">
      <a class="hl-case" href="/docs/use-cases/systems">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/></svg></span>
        <span>
          <span class="hl-case-title">Systems programming</span>
          <span class="hl-case-text">Native x86-64 and AArch64 binaries with predictable latency and direct C FFI.</span>
        </span>
      </a>
      <a class="hl-case" href="/docs/use-cases/games">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="7" width="20" height="10" rx="4"/><path d="M7 11v2M6 12h2M16 11h.01M18 13h.01"/></svg></span>
        <span>
          <span class="hl-case-title">Game development</span>
          <span class="hl-case-text">Hold a 16ms frame budget with zero garbage-collection pauses.</span>
        </span>
      </a>
      <a class="hl-case" href="/docs/use-cases/web-services">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a15 15 0 0 1 0 18 15 15 0 0 1 0-18"/></svg></span>
        <span>
          <span class="hl-case-title">Web services</span>
          <span class="hl-case-text">HTTP routing, typed database access, and JSON compiled into one binary.</span>
        </span>
      </a>
      <a class="hl-case" href="/docs/use-cases/cli-tools">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9l3 3-3 3M13 15h4"/></svg></span>
        <span>
          <span class="hl-case-title">CLI tools</span>
          <span class="hl-case-text">Single-file distribution with instant cold start and kilobyte-scale AOT binaries.</span>
        </span>
      </a>
      <a class="hl-case" href="/docs/use-cases/operating-systems">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 4h16v16H4z"/><path d="M4 9h16M9 9v11"/></svg></span>
        <span>
          <span class="hl-case-title">Operating systems</span>
          <span class="hl-case-text">Freestanding <code>--kernel</code> builds with no allocator and no runtime underneath.</span>
        </span>
      </a>
      <a class="hl-case" href="/docs/use-cases/typescript-migration">
        <span class="hl-case-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 8h12l-3-3M20 16H8l3 3"/></svg></span>
        <span>
          <span class="hl-case-title">TypeScript migration</span>
          <span class="hl-case-text">Check existing TypeScript today, compile hot paths ahead of time, move to Home at your own pace.</span>
        </span>
      </a>
    </div>
  </div>
</section>

<section class="hl-section">
  <div class="hl-inner">
    <h2 class="hl-title">From install to native binary</h2>
    <p class="hl-lead">Install a release binary in one line, or build from source using the Pantry-pinned Zig toolchain.</p>
    <div class="hl-steps">
      <div class="hl-step">
        <div>
          <div class="hl-step-head">
            <span class="hl-step-index">01</span>
            <h3 class="hl-step-title">Install Home</h3>
          </div>
          <p class="hl-step-text">Installs the unified <code>home</code> binary for macOS, Linux, or Windows (Git Bash / WSL).</p>
        </div>
        <div class="hl-code">

```bash
curl -fsSL https://raw.githubusercontent.com/home-lang/home/main/install.sh | bash
```

  </div>
      </div>
      <div class="hl-step">
        <div>
          <div class="hl-step-head">
            <span class="hl-step-index">02</span>
            <h3 class="hl-step-title">Write a program</h3>
          </div>
          <p class="hl-step-text">Functions, types, and string interpolation behave the way you expect.</p>
        </div>
        <div class="hl-code">

```home
// hello.home
fn main() {
  let name = "Home"
  print("Hello, {name}!")
}
```

  </div>
      </div>
      <div class="hl-step">
        <div>
          <div class="hl-step-head">
            <span class="hl-step-index">03</span>
            <h3 class="hl-step-title">Build and run</h3>
          </div>
          <p class="hl-step-text">Produces a standalone native executable with nothing to install alongside it.</p>
        </div>
        <div class="hl-code">

```bash
home build hello.home
./hello
# Hello, Home!
```

  </div>
      </div>
    </div>
  </div>
</section>

<section class="hl-section">
  <div class="hl-inner">
    <h2 class="hl-title">Where Home stands today</h2>
    <p class="hl-lead">Home is under active development, and every page says plainly what works today and what is still maturing.</p>
    <div class="hl-status">
      <div class="hl-status-row">
        <span class="hl-status-name">Lexer, parser, type inference</span>
        <span class="hl-pill is-ready">Usable today</span>
        <span class="hl-status-note">Handles the documented language surface and is regression-gated on every change.</span>
      </div>
      <div class="hl-status-row">
        <span class="hl-status-name">TypeScript checking (<code>home tsc</code>)</span>
        <span class="hl-pill is-ready">Usable today</span>
        <span class="hl-status-note">3,748 / 3,817 runnable conformance cases (98.2%), 30 / 30 CLI &amp; checker suites, and 0 reachable diagnostic codes remaining.</span>
      </div>
      <div class="hl-status-row">
        <span class="hl-status-name">WebAssembly &amp; browser playground</span>
        <span class="hl-pill is-ready">Usable today</span>
        <span class="hl-status-note">Pure Zig <code>wasm32-wasi</code> backend and ~358 KiB client-side browser compiler with WAT, AST, and shareable links.</span>
      </div>
      <div class="hl-status-row">
        <span class="hl-status-name">Native &amp; JS/TS AOT codegen</span>
        <span class="hl-pill is-progress">Maturing</span>
        <span class="hl-status-note">Direct x86-64 and AArch64 emitters, freestanding <code>--kernel</code> builds, and whole-program JS/TS AOT with zero-JIT <code>libhome-aot-rt</code>.</span>
      </div>
      <div class="hl-status-row">
        <span class="hl-status-name">Bun &amp; Node.js runtime</span>
        <span class="hl-pill is-progress">Maturing</span>
        <span class="hl-status-note">Unified runtime with 24 of 47 <code>node:*</code> modules callable today and 552 / 1,193 Bun runtime files integrated.</span>
      </div>
    </div>
    <a class="hl-status-link" href="/docs/CAPABILITY_MATRIX">Read the full capability matrix</a>
  </div>
</section>

<section class="hl-close">
  <h2 class="hl-title">Try Home on something small</h2>
  <p class="hl-lead">Run <code>home tsc --noEmit</code> on a TypeScript repo, or build a small CLI in <code>.home</code>. Fifteen minutes is enough to see how it feels.</p>
  <div class="hl-close-actions">
    <a class="BPButton BPButton-brand" href="/docs/guide/getting-started">Start the guide</a>
    <a class="BPButton BPButton-alt" href="/docs/features/typescript">Explore the TypeScript compiler</a>
  </div>
</section>

</div>
