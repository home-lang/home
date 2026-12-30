---
layout: home
title: Home Programming Language
description: Build native executables with no garbage collector, drop in for tsc, compile JS/TS ahead of time, and target WebAssembly from one binary.
---

<link rel="stylesheet" href="/home-bento.css">

<div class="hb-page">
<section class="hb-hero" aria-labelledby="hb-hero-title">
  <div class="hb-pane hb-pitch">
    <a class="hb-announce" href="/docs/COMPATIBILITY_STATUS">
      <span class="hb-announce-dot" aria-hidden="true"></span>
      <span>98.9% Node.js · 98.3% TS conformance</span>
      <svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg>
    </a>
    <div class="hb-pitch-main">
      <img class="hb-mark" src="/favicon.svg" width="52" height="52" alt="Home programming language mark">
      <h1 id="hb-hero-title" class="hb-title">Systems code that reads like TypeScript.</h1>
      <p class="hb-tagline">Native binaries with no garbage collector. One binary compiles Home, checks TypeScript, and runs Node and Bun.</p>
      <div class="hb-ctas">
        <a class="hb-pill hb-pill--primary" href="/docs/guide/getting-started">
          <span>Get started</span>
          <span class="hb-pill-disc" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></span>
        </a>
        <a class="hb-pill hb-pill--ghost" href="/docs/playground">Playground</a>
        <a class="hb-pill hb-pill--ghost" href="https://github.com/home-lang/home">GitHub</a>
      </div>
      <div class="hb-install" aria-label="Quick start command">
        <span class="hb-install-prompt" aria-hidden="true">$</span>
        <code>home build src/main.home -o app &amp;&amp; home tsc --noEmit</code>
      </div>
      <ul class="hb-targets" aria-label="Targets and capabilities">
        <li>x86-64</li>
        <li>AArch64</li>
        <li>WASM</li>
        <li>Drop-in tsc</li>
        <li>Node &amp; Bun</li>
      </ul>
    </div>
  </div>
  <div class="hb-pane hb-backdrop hb-stage">
    <div class="hb-window" role="region" aria-label="Home compiler code showcase">
      <input type="radio" name="hb-hero-tab" id="hb-hero-home" class="hb-radio" checked>
      <input type="radio" name="hb-hero-tab" id="hb-hero-ts" class="hb-radio">
      <input type="radio" name="hb-hero-tab" id="hb-hero-cli" class="hb-radio">
      <div class="hb-win-bar">
        <span class="hb-win-brand"><img src="/logo.svg" width="16" height="16" alt=""><span>Home</span></span>
        <div class="hb-win-tabs" role="tablist" aria-label="Code examples">
          <label for="hb-hero-home" class="hb-win-tab">users.home</label>
          <label for="hb-hero-ts" class="hb-win-tab">server.ts</label>
          <label for="hb-hero-cli" class="hb-win-tab">terminal</label>
        </div>
        <span class="hb-win-status"><span class="hb-live-dot" aria-hidden="true"></span><span>Native binary</span></span>
      </div>
      <div class="hb-win-grid">
        <div class="hb-win-code">
          <div class="hb-hero-panel" data-hero="home">
<pre><code><span class="tok-kw">struct</span> <span class="tok-ty">User</span> {
  id: <span class="tok-ty">int</span>,
  name: <span class="tok-ty">string</span>,
}

<span class="tok-kw">async fn</span> <span class="tok-fn">users</span>(): <span class="tok-ty">Result</span>&lt;[]<span class="tok-ty">User</span>, <span class="tok-ty">Error</span>&gt; {
  <span class="tok-kw">let</span> res = <span class="tok-kw">await</span> http.<span class="tok-fn">get</span>(<span class="tok-str">"/api/users"</span>)?
  <span class="tok-kw">return await</span> res.<span class="tok-fn">json</span>()
}

<span class="tok-kw">async fn</span> <span class="tok-fn">main</span>() {
  <span class="tok-kw">match await</span> <span class="tok-fn">users</span>() {
    <span class="tok-ty">Ok</span>(list) =&gt; <span class="tok-fn">print</span>(<span class="tok-str">"{list.len()} users"</span>),
    <span class="tok-ty">Err</span>(e) =&gt; <span class="tok-fn">print</span>(<span class="tok-str">"failed: {e}"</span>),
  }
}</code></pre>
          </div>
          <div class="hb-hero-panel" data-hero="ts">
<pre><code><span class="tok-com">// Plain TypeScript checked and compiled by the same binary.</span>
<span class="tok-kw">import</span> { readFile } <span class="tok-kw">from</span> <span class="tok-str">'node:fs/promises'</span>

<span class="tok-kw">interface</span> <span class="tok-ty">Config</span> {
  host: <span class="tok-ty">string</span>
  port: <span class="tok-ty">number</span>
}

<span class="tok-kw">const</span> raw = <span class="tok-kw">await</span> <span class="tok-fn">readFile</span>(<span class="tok-str">'home.json'</span>, <span class="tok-str">'utf8'</span>)
<span class="tok-kw">const</span> config: <span class="tok-ty">Config</span> = <span class="tok-ty">JSON</span>.<span class="tok-fn">parse</span>(raw)

console.<span class="tok-fn">log</span>(<span class="tok-str">`${config.host}:${config.port}`</span>)</code></pre>
          </div>
          <div class="hb-hero-panel" data-hero="cli">
<pre><code><span class="tok-com"># Native executable with no runtime shipped beside it</span>
$ <span class="tok-fn">home</span> build src/main.home -o app

<span class="tok-com"># Drop-in TypeScript checking using your tsconfig.json</span>
$ <span class="tok-fn">home</span> tsc --noEmit
<span class="tok-str">0 errors in 9.0 ms (64 modules, Apple M3 Pro)</span>

<span class="tok-com"># Ahead-of-time native binary from TypeScript or JS</span>
$ <span class="tok-fn">home</span> compile server.ts --aot --trim -o server
<span class="tok-str">wrote server (34 KB, 5.8 ms cold start)</span></code></pre>
          </div>
        </div>
        <aside class="hb-win-side" aria-label="Verified compiler metrics">
          <div class="hb-side-head"><span>Toolchain</span><span class="hb-side-badge">Verified</span></div>
          <div class="hb-telemetry">
            <div class="hb-tel-row"><span class="hb-tel-k">GC pauses</span><span class="hb-tel-v">0 ms</span><span class="hb-tel-sub">Ownership and borrowing</span></div>
            <div class="hb-tel-row"><span class="hb-tel-k">AOT binary</span><span class="hb-tel-v">34 KB · 5.8 ms</span><span class="hb-tel-sub">3.7 MiB RSS, zero JIT warmup</span></div>
            <div class="hb-tel-row"><span class="hb-tel-k">TypeScript</span><span class="hb-tel-v">2.00x faster</span><span class="hb-tel-sub">Startup vs tsc 7.1, 30/30 suites</span></div>
            <div class="hb-tel-row"><span class="hb-tel-k">Node.js runtime</span><span class="hb-tel-v">98.9% parallel</span><span class="hb-tel-sub">1,213 / 1,213 core exports</span></div>
          </div>
          <div class="hb-tel-foot"><span>Pinned M3 Pro runs</span><a class="hb-inline-link" href="/docs/PARITY-STATUS"><span>Inspect data</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a></div>
        </aside>
      </div>
    </div>
  </div>
</section>

<section class="hb-pane hb-metrics" aria-label="Verified parity metrics">
  <div class="hb-metrics-grid">
    <div><span class="hb-metric-val">3,778 / 3,842</span><span class="hb-metric-lbl">TypeScript conformance runnable cases passing (98.3%)</span></div>
    <div><span class="hb-metric-val">2,690 / 2,720</span><span class="hb-metric-lbl">Official Node.js test/parallel passing (98.9%)</span></div>
    <div><span class="hb-metric-val">5.8 ms / 34 KB</span><span class="hb-metric-lbl">JS/TS AOT cold start and binary size on ast_transform</span></div>
    <div><span class="hb-metric-val">1,213 / 1,213</span><span class="hb-metric-lbl">Node.js v22 core exports across 53 built-in modules</span></div>
  </div>
  <div class="hb-metrics-foot">
    <span>Generated directly from the repository's parity and benchmark harnesses on pinned hardware.</span>
    <a class="hb-inline-link" href="/docs/COMPATIBILITY_STATUS"><span>See live compatibility roadmap</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
  </div>
</section>

<section class="hb-pane hb-band" aria-labelledby="hb-cap-heading">
  <div class="hb-lead-group">
    <h2 id="hb-cap-heading">One binary across the whole stack.</h2>
    <p>Compile native Home, drop in for tsc, build tiny AOT executables, and run Node and Bun codebases from a single cache and language server.</p>
  </div>
  <input type="radio" name="hb-cap-tab" id="hb-cap-lang" class="hb-radio" checked>
  <input type="radio" name="hb-cap-tab" id="hb-cap-tsc" class="hb-radio">
  <input type="radio" name="hb-cap-tab" id="hb-cap-aot" class="hb-radio">
  <input type="radio" name="hb-cap-tab" id="hb-cap-runtime" class="hb-radio">
  <input type="radio" name="hb-cap-tab" id="hb-cap-wasm" class="hb-radio">
  <div class="hb-tabs-ui">
    <div class="hb-tabs-list" role="tablist" aria-label="Home capabilities">
      <label for="hb-cap-lang" class="hb-tab-pill">Home Language</label>
      <label for="hb-cap-tsc" class="hb-tab-pill">TypeScript (tsc)</label>
      <label for="hb-cap-aot" class="hb-tab-pill">JS/TS AOT</label>
      <label for="hb-cap-runtime" class="hb-tab-pill">Node &amp; Bun Runtime</label>
      <label for="hb-cap-wasm" class="hb-tab-pill">Comptime &amp; WASM</label>
    </div>
    <div class="hb-cap-panel" data-cap="lang">
      <div class="hb-cap-copy">
        <h3>Ownership safety with TypeScript clarity</h3>
        <p>Exhaustive pattern matching, Result error propagation, and compile-time ownership give you predictable native latency without fighting punctuation.</p>
        <ul class="hb-cap-points">
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Exhaustive match over enums, tuples, structs, and ranges.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Ownership and borrowing settled at compile time with zero collector pauses.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Direct C FFI and freestanding --kernel builds with no hidden runtime.</span></li>
        </ul>
        <a class="hb-text-link" href="/docs/features/pattern-matching"><span>Explore language features</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
      </div>
      <div class="hb-code-card">
        <div class="hb-code-card-head"><span>router.home</span><span>native arm64 / x86-64</span></div>
<pre><code><span class="tok-kw">enum</span> <span class="tok-ty">Route</span> {
  <span class="tok-ty">Health</span>,
  <span class="tok-ty">User</span>(<span class="tok-ty">int</span>),
  <span class="tok-ty">NotFound</span>,
}

<span class="tok-kw">fn</span> <span class="tok-fn">status</span>(route: <span class="tok-ty">Route</span>): <span class="tok-ty">int</span> {
  <span class="tok-kw">match</span> route {
    <span class="tok-ty">Route</span>.<span class="tok-ty">Health</span> =&gt; <span class="tok-num">200</span>,
    <span class="tok-ty">Route</span>.<span class="tok-ty">User</span>(id) <span class="tok-kw">if</span> id &gt; <span class="tok-num">0</span> =&gt; <span class="tok-num">200</span>,
    _ =&gt; <span class="tok-num">404</span>,
  }
}</code></pre>
      </div>
    </div>
    <div class="hb-cap-panel" data-cap="tsc">
      <div class="hb-cap-copy">
        <h3>Your existing TypeScript already checks here</h3>
        <p>Point home tsc at the tsconfig.json in your repository today. Same TSxxxx diagnostic codes, same exit status, and up to 2.00x faster startup than tsc 7.1.</p>
        <ul class="hb-cap-points">
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>3,778 / 3,842 runnable conformance cases passing (98.3%).</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>30 / 30 TypeScript CLI and checker parity suites green.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>76 / 80 LSP 3.17 / 3.18 methods routed for mixed TS and .home repos.</span></li>
        </ul>
        <a class="hb-text-link" href="/docs/features/typescript"><span>How the TypeScript compiler works</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
      </div>
      <div class="hb-code-card">
        <div class="hb-code-card-head"><span>terminal</span><span>drop-in tsc</span></div>
<pre><code><span class="tok-com"># Check an existing TypeScript project with zero config changes</span>
$ <span class="tok-fn">home</span> tsc --noEmit

<span class="tok-com"># Exact TSxxxx diagnostic codes and exit status for CI</span>
<span class="tok-str">src/index.ts(14,12): error TS2345: Argument of type 'string'</span>
<span class="tok-str">  is not assignable to parameter of type 'number'.</span>

<span class="tok-com"># Incremental watch mode while you edit</span>
$ <span class="tok-fn">home</span> tsc --watch</code></pre>
      </div>
    </div>
    <div class="hb-cap-panel" data-cap="aot">
      <div class="hb-cap-copy">
        <h3>Whole-program JS/TS ahead-of-time binaries</h3>
        <p>Compile TypeScript and JavaScript hot paths into tiny native executables linked against libhome-aot-rt with no JIT warmup and kilobyte-scale output.</p>
        <ul class="hb-cap-points">
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>5.8 ms cold start vs 14.8 ms on Bun and 64.6 ms on Node.js.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>3.7 MiB peak memory and 34 KB trimmed native executable on ast_transform.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Byte-identical checksums verified across every benchmark run.</span></li>
        </ul>
        <a class="hb-text-link" href="/docs/TS_AOT_SUBSET"><span>Read the AOT specification</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
      </div>
      <div class="hb-code-card">
        <div class="hb-code-card-head"><span>terminal</span><span>--aot --trim</span></div>
<pre><code><span class="tok-com"># Compile TypeScript ahead of time into a tiny native executable</span>
$ <span class="tok-fn">home</span> compile cli.ts --aot --trim -o my-cli

$ ls -lh my-cli
<span class="tok-str">-rwxr-xr-x  1 user  staff   34K  my-cli</span>

$ ./my-cli --bench
<span class="tok-str">cold start: 5.8 ms · peak rss: 3.7 MiB · checksum: ok</span></code></pre>
      </div>
    </div>
    <div class="hb-cap-panel" data-cap="runtime">
      <div class="hb-cap-copy">
        <h3>Native Node.js and Bun compatibility</h3>
        <p>Run scripts, servers, and test suites through Home's unified runtime backed by zig-js and native Zig crypto, TLS, HTTP/2, zstd, and SQLite bindings.</p>
        <ul class="hb-cap-points">
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>2,690 / 2,720 runnable official Node.js test/parallel suites passing (98.9%).</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>100% Node.js v22 core API surface (1,213 / 1,213 exports across 53 modules).</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Native Bun.serve, Bun.password, Bun.zstd, bun:sqlite, and bun:test runner.</span></li>
        </ul>
        <a class="hb-text-link" href="/docs/PARITY-NODE"><span>Inspect Node.js and Bun parity</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
      </div>
      <div class="hb-code-card">
        <div class="hb-code-card-head"><span>api.ts</span><span>home run</span></div>
<pre><code><span class="tok-kw">import</span> { Database } <span class="tok-kw">from</span> <span class="tok-str">'bun:sqlite'</span>

<span class="tok-kw">const</span> db = <span class="tok-kw">new</span> <span class="tok-ty">Database</span>(<span class="tok-str">':memory:'</span>)
db.<span class="tok-fn">run</span>(<span class="tok-str">'CREATE TABLE items (id INT, name TEXT)'</span>)

<span class="tok-kw">export default</span> {
  port: <span class="tok-num">3000</span>,
  <span class="tok-fn">fetch</span>() {
    <span class="tok-kw">return</span> <span class="tok-ty">Response</span>.<span class="tok-fn">json</span>({ ok: <span class="tok-kw">true</span>, runtime: <span class="tok-str">'home'</span> })
  },
}</code></pre>
      </div>
    </div>
    <div class="hb-cap-panel" data-cap="wasm">
      <div class="hb-cap-copy">
        <h3>Compile-time execution and WebAssembly</h3>
        <p>Run real Home code during compilation alongside hygienic AST macros, or compile straight to wasm32-wasi in the ~358 KiB browser playground.</p>
        <ul class="hb-cap-points">
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Comptime computes lookup tables, specializes generics, and validates config.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Pure Zig wasm32-wasi backend with WAT disassembly and AST inspection.</span></li>
          <li><svg class="hb-cap-check" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6L9 17l-5-5"/></svg><span>Try Home directly in the browser with shareable URLs and zero install.</span></li>
        </ul>
        <a class="hb-text-link" href="/docs/playground"><span>Open the Web Playground</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
      </div>
      <div class="hb-code-card">
        <div class="hb-code-card-head"><span>lookup.home</span><span>comptime + wasm32</span></div>
<pre><code><span class="tok-kw">comptime fn</span> <span class="tok-fn">squares</span>(): [<span class="tok-num">8</span>]<span class="tok-ty">int</span> {
  <span class="tok-kw">let mut</span> out = [<span class="tok-num">0</span>; <span class="tok-num">8</span>]
  <span class="tok-kw">for</span> i <span class="tok-kw">in</span> <span class="tok-num">0</span>..<span class="tok-num">8</span> {
    out[i] = i * i
  }
  <span class="tok-kw">return</span> out
}

<span class="tok-kw">const</span> TABLE = <span class="tok-kw">comptime</span> <span class="tok-fn">squares</span>()</code></pre>
      </div>
    </div>
  </div>
</section>

<section class="hb-pair" aria-label="Benchmarks at a glance">
  <div class="hb-pane hb-bench-pane">
    <span class="hb-bench-eyebrow">TypeScript Checking</span>
    <h2>Home vs tsc 7.1 on Apple M3 Pro</h2>
    <p class="hb-bench-sub">15-run interleaved medians on strict --noEmit projects against native TypeScript 7.1.1-rc. Lower is better.</p>
    <div class="hb-table-wrap">
      <table class="hb-table">
        <thead>
          <tr><th>Workload</th><th class="num">tsc 7.1</th><th class="num">Home</th><th class="num">Speedup</th></tr>
        </thead>
        <tbody>
          <tr><td class="is-name">Startup (1 small file)</td><td class="num">9.8 ms</td><td class="num is-win">4.9 ms</td><td class="num is-win">2.00x</td></tr>
          <tr><td class="is-name">256 independent files</td><td class="num">33.4 ms</td><td class="num is-win">25.2 ms</td><td class="num is-win">1.33x</td></tr>
          <tr><td class="is-name">64 modules (8 barrels)</td><td class="num">11.8 ms</td><td class="num is-win">9.0 ms</td><td class="num is-win">1.31x</td></tr>
          <tr><td class="is-name">2,048 type predicates</td><td class="num">311.8 ms</td><td class="num is-win">244.5 ms</td><td class="num is-win">1.28x</td></tr>
          <tr><td class="is-name">256 variadic tuples</td><td class="num">37.5 ms</td><td class="num is-win">29.6 ms</td><td class="num is-win">1.27x</td></tr>
          <tr><td class="is-name">Deep conditional types</td><td class="num">22.1 ms</td><td class="num is-win">19.4 ms</td><td class="num is-win">1.14x</td></tr>
        </tbody>
      </table>
    </div>
    <a class="hb-text-link" href="/docs/TS_PERFORMANCE"><span>Read the 5-compiler benchmark matrix</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
  </div>
  <div class="hb-pane hb-bench-pane">
    <span class="hb-bench-eyebrow">Ahead-of-Time Codegen</span>
    <h2>JS/TS AOT build (--aot --trim)</h2>
    <p class="hb-bench-sub">5-run medians on ast_transform (98,298 AST nodes, byte-identical checksums across every runtime).</p>
    <div class="hb-table-wrap">
      <table class="hb-table">
        <thead>
          <tr><th>Variant</th><th class="num">Cold start</th><th class="num">Memory</th><th class="num">Binary</th></tr>
        </thead>
        <tbody>
          <tr><td class="is-name">Home AOT</td><td class="num is-win">5.8 ms</td><td class="num is-win">3.7 MiB</td><td class="num is-win">34 KB</td></tr>
          <tr><td>Bun run</td><td class="num">14.8 ms</td><td class="num">11.1 MiB</td><td class="num">-</td></tr>
          <tr><td>Node.js</td><td class="num">64.6 ms</td><td class="num">41.6 MiB</td><td class="num">-</td></tr>
          <tr><td>Legacy bytecode</td><td class="num">261.5 ms</td><td class="num">106.1 MiB</td><td class="num">46.9 MiB</td></tr>
        </tbody>
      </table>
    </div>
    <a class="hb-text-link" href="/docs/TS_AOT_SUBSET"><span>Explore the JS/TS AOT subset</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
  </div>
</section>

<section class="hb-pane hb-band" aria-labelledby="hb-build-heading">
  <div class="hb-lead-group">
    <h2 id="hb-build-heading">Built where heavy runtimes get in the way.</h2>
    <p>Tight frame budgets, freestanding kernels, instant CLIs, and mixed TypeScript repositories.</p>
  </div>
  <div class="hb-pillars">
    <a class="hb-pillar" href="/docs/use-cases/systems">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/></svg></span>
      <h3><span>Systems programming</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>Native x86-64 and AArch64 binaries with predictable latency and direct C FFI.</p>
    </a>
    <a class="hb-pillar" href="/docs/use-cases/games">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="7" width="20" height="10" rx="4"/><path d="M7 11v2M6 12h2M16 11h.01M18 13h.01"/></svg></span>
      <h3><span>Game development</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>Hold a 16ms frame budget with compile-time ownership and zero GC pauses.</p>
    </a>
    <a class="hb-pillar" href="/docs/use-cases/web-services">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a15 15 0 0 1 0 18 15 15 0 0 1 0-18"/></svg></span>
      <h3><span>Web services</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>HTTP routing, typed SQLite and Postgres access, and JSON compiled into one binary.</p>
    </a>
    <a class="hb-pillar" href="/docs/use-cases/cli-tools">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9l3 3-3 3M13 15h4"/></svg></span>
      <h3><span>CLI tools</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>Single-file distribution with instant cold start and kilobyte-scale AOT executables.</p>
    </a>
    <a class="hb-pillar" href="/docs/use-cases/operating-systems">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M4 4h16v16H4z"/><path d="M4 9h16M9 9v11"/></svg></span>
      <h3><span>Operating systems</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>Freestanding --kernel builds with no allocator and no runtime underneath.</p>
    </a>
    <a class="hb-pillar" href="/docs/use-cases/typescript-migration">
      <span class="hb-pillar-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M4 8h12l-3-3M20 16H8l3 3"/></svg></span>
      <h3><span>TypeScript migration</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></h3>
      <p>Check existing TypeScript today, compile hot paths AOT, and move to Home at your pace.</p>
    </a>
  </div>
</section>

<section class="hb-pane hb-band" aria-labelledby="hb-start-heading">
  <div class="hb-lead-group">
    <h2 id="hb-start-heading">From install to native binary.</h2>
    <p>Three steps to run your first program, plus an honest snapshot of what is ready today.</p>
  </div>
  <div class="hb-steps">
    <div class="hb-step">
      <div class="hb-step-top"><span class="hb-step-num">01</span><h3>Install Home</h3></div>
      <p>Installs the single home binary for macOS, Linux, or Windows (Git Bash / WSL).</p>
<pre><code>$ curl -fsSL https://raw.githubusercontent.com/home-lang/home/main/install.sh | bash</code></pre>
    </div>
    <div class="hb-step">
      <div class="hb-step-top"><span class="hb-step-num">02</span><h3>Write a program</h3></div>
      <p>Functions, types, and string interpolation behave the way you already expect.</p>
<pre><code><span class="tok-kw">fn</span> <span class="tok-fn">main</span>() {
  <span class="tok-kw">let</span> name = <span class="tok-str">"Home"</span>
  <span class="tok-fn">print</span>(<span class="tok-str">"Hello, {name}!"</span>)
}</code></pre>
    </div>
    <div class="hb-step">
      <div class="hb-step-top"><span class="hb-step-num">03</span><h3>Build and run</h3></div>
      <p>Produces a standalone native executable with nothing to ship alongside it.</p>
<pre><code>$ <span class="tok-fn">home</span> build hello.home
$ ./hello
<span class="tok-str">Hello, Home!</span></code></pre>
    </div>
  </div>
  <div class="hb-status-list" aria-label="Component readiness">
    <div class="hb-status-row"><span class="hb-status-name">Lexer, parser, type inference</span><span class="hb-status-pill hb-status-pill--ready">Usable today</span><span class="hb-status-note">Covers the documented language surface and is regression-gated on every commit.</span></div>
    <div class="hb-status-row"><span class="hb-status-name">TypeScript checking (home tsc)</span><span class="hb-status-pill hb-status-pill--ready">Usable today</span><span class="hb-status-note">3,778 / 3,842 runnable conformance cases (98.3%), 30 / 30 CLI parity suites, 76 / 80 LSP methods.</span></div>
    <div class="hb-status-row"><span class="hb-status-name">Node.js &amp; Bun runtime</span><span class="hb-status-pill hb-status-pill--ready">Usable today</span><span class="hb-status-note">2,690 / 2,720 official Node.js test/parallel passing (98.9%) and 1,213 / 1,213 core exports across 53 modules.</span></div>
    <div class="hb-status-row"><span class="hb-status-name">WebAssembly &amp; browser playground</span><span class="hb-status-pill hb-status-pill--ready">Usable today</span><span class="hb-status-note">Pure Zig wasm32-wasi backend and ~358 KiB client-side browser compiler with WAT and AST views.</span></div>
    <div class="hb-status-row"><span class="hb-status-name">Native &amp; JS/TS AOT codegen</span><span class="hb-status-pill hb-status-pill--active">Maturing</span><span class="hb-status-note">Direct x86-64 and AArch64 emitters, freestanding --kernel builds, and whole-program JS/TS AOT.</span></div>
  </div>
  <a class="hb-text-link" href="/docs/CAPABILITY_MATRIX"><span>Read the full capability matrix</span><svg class="hb-link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></a>
</section>

<section class="hb-pair" aria-label="Questions and getting started">
  <div class="hb-pane hb-faq-pane">
    <h2>Common questions</h2>
    <div class="hb-faq-stack">
      <details open>
        <summary><span>Can I run home tsc on an existing TypeScript repo?</span><svg class="hb-faq-plus" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg></summary>
        <p>Yes. Run home tsc --noEmit directly against your existing tsconfig.json. It emits matching TSxxxx diagnostic codes and exit statuses so CI scripts keep working without rewrites.</p>
      </details>
      <details>
        <summary><span>Does Home use a garbage collector?</span><svg class="hb-faq-plus" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg></summary>
        <p>No. Native .home executables settle ownership and borrowing at compile time for predictable latency and zero GC pauses, including freestanding --kernel targets.</p>
      </details>
      <details>
        <summary><span>How compatible is the Node.js and Bun runtime?</span><svg class="hb-faq-plus" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg></summary>
        <p>Home implements 100% of the Node.js v22 core API surface (1,213 exports across 53 modules), passes 98.9% of runnable official Node.js test/parallel suites, and ships native Bun APIs like Bun.serve, bun:sqlite, and bun:test.</p>
      </details>
      <details>
        <summary><span>Can I try Home without installing anything?</span><svg class="hb-faq-plus" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg></summary>
        <p>Yes. The Web Playground runs the ~358 KiB WebAssembly build of the Home compiler directly in your browser with live execution, WAT disassembly, AST inspection, and shareable links.</p>
      </details>
      <details>
        <summary><span>Is Home open source?</span><svg class="hb-faq-plus" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg></summary>
        <p>Yes. The compiler, TypeScript front end, native runtime, and standard library are developed openly on GitHub under the MIT license.</p>
      </details>
    </div>
  </div>
  <div class="hb-pane hb-backdrop hb-cta-card">
    <h2>Try Home on something real.</h2>
    <p>Run home tsc --noEmit on a TypeScript repo, or compile your first .home binary in under a minute.</p>
    <div class="hb-cta-actions">
      <a class="hb-pill hb-pill--primary" href="/docs/guide/getting-started">
        <span>Start the guide</span>
        <span class="hb-pill-disc" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12h14"/><path d="M13 5l7 7-7 7"/></svg></span>
      </a>
      <a class="hb-pill hb-pill--glass" href="/docs/playground">Web Playground</a>
      <a class="hb-pill hb-pill--glass" href="/docs/features/typescript">TypeScript Compiler</a>
    </div>
  </div>
</section>
</div>
