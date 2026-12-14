# Home Compute Benchmark Suite

Same-machine, rotating-round compute benchmarks comparing Home against Bun, Node.js, Deno, C (`-O3`), and Rust (`-O`) on identical algorithms with deterministic checksum verification (`#818`).

## Kernels

| Kernel | JS/TS | C (`-O3`) | Rust (`-O`) | Focus |
| --- | --- | --- | --- | --- |
| `nbody` | `js/nbody.mjs` | `c/nbody.c` | `rust/nbody.rs` | Floating-point symplectic integration |
| `fannkuch-redux` | `js/fannkuch-redux.mjs` | `c/fannkuch-redux.c` | `rust/fannkuch-redux.rs` | Indexed integer permutation loops |
| `binary-trees` | `js/binary-trees.mjs` | `c/binary-trees.c` | `rust/binary-trees.rs` | Allocation & traversal / GC pressure |
| `spectral-norm` | `js/spectral-norm.mjs` | `c/spectral-norm.c` | `rust/spectral-norm.rs` | Nested float64 array inner products |
| `mandelbrot` | `js/mandelbrot.mjs` | `c/mandelbrot.c` | `rust/mandelbrot.rs` | Tight escape-time loops + FNV-1a checksum |
| `json-roundtrip` | `js/json-roundtrip.mjs` | — | — | `JSON.parse` / `JSON.stringify` throughput |
| `regex-redux` | `js/regex-redux.mjs` | — | — | Multi-pattern regex match & replacement |
| `http-throughput` | `js/http-throughput.mjs` | — | — | Loopback `node:http` keep-alive requests |

## Running

```bash
# Full scale (default 5 rotating rounds, 1 warmup)
bun run bench:compute

# Quick scale (completes end-to-end on zig-js interpreter builds as well as JIT/native)
bun run bench:compute -- --quick --rounds 3

# Filter runtimes/kernels and emit JSON evidence artifact
bun run bench:compute -- --runtimes home,bun,node,c,rust --kernels nbody,mandelbrot --json bench/compute/results/latest.json
```

## Methodology

- **Single-machine rotating rounds**: every round rotates runtime execution order `(round + offset) % runtimes.length` so thermal throttling and background noise affect all lanes equally.
- **Strict verification**: every kernel prints a deterministic output checksum. Any mismatch fails that runtime cell rather than publishing unverified timings. C builds pass `-ffp-contract=off` so IEEE-754 rounding matches Rust and JavaScript bit-for-bit.
- **Reporting**: reports median wall-clock time (`ms`), sample standard deviation, peak resident set size (`MB` via `/usr/bin/time`), exact hardware (CPU model, core count, OS/arch), and pinned runtime/compiler versions.
- **Honest failure cells**: runtimes that do not yet implement a surface (e.g. `node:http` or full-scale step budgets in the `zig-js` interpreter build of `home-tool`) are reported explicitly as `FAIL (...)` rather than omitted.
- **Release tracking**: `.github/workflows/compute-bench.yml` runs on `release: published` and `workflow_dispatch`, uploading both Markdown and JSON artifacts.

## Sample Baseline (`--quick --rounds 3 --warmup 1`)

Measured on **Apple M3 Pro (11 cores)**, `darwin 27.2.0 (arm64)`, 2026-12-14:

- `home`: `home-tool 1.2.0` (`zig-js` interpreter build)
- `bun`: `1.4.4`
- `node`: `v26.13.1`
- `c`: `clang 21.1.8 (-O3 -ffp-contract=off)`
- `rust`: `rustc 1.98.1 (-C opt-level=3)`

| Kernel | Scale | Home (`home-tool`) | Bun | Node.js | C (`-O3`) | Rust (`-O`) | Home vs C |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `nbody` | `5000` | 216.74 ± 51.88 ms (53.4 MB) | 29.71 ± 27.99 ms (14.5 MB) | 83.86 ± 20.36 ms (57.3 MB) | 11.65 ± 4.27 ms (1.7 MB) | 9.80 ± 0.73 ms (1.9 MB) | 18.60x |
| `fannkuch-redux` | `7` | 111.75 ± 2.58 ms (53.7 MB) | 17.16 ± 2.33 ms (15.0 MB) | 54.78 ± 12.29 ms (54.2 MB) | 5.19 ± 0.64 ms (1.7 MB) | 6.06 ± 0.17 ms (1.9 MB) | 21.53x |
| `binary-trees` | `10` | 178.07 ± 5.85 ms (65.3 MB) | 16.09 ± 1.48 ms (22.2 MB) | 47.10 ± 5.95 ms (58.0 MB) | 6.44 ± 0.24 ms (1.8 MB) | 6.99 ± 0.22 ms (2.0 MB) | 27.65x |
| `spectral-norm` | `100` | 240.43 ± 42.82 ms (53.0 MB) | 17.68 ± 2.16 ms (17.3 MB) | 45.52 ± 2.46 ms (59.1 MB) | 4.80 ± 0.26 ms (1.7 MB) | 4.77 ± 2.14 ms (1.9 MB) | 50.09x |
| `mandelbrot` | `200` | 234.35 ± 91.57 ms (53.3 MB) | 22.78 ± 10.05 ms (18.6 MB) | 70.63 ± 15.47 ms (58.2 MB) | 7.20 ± 0.43 ms (1.7 MB) | 6.95 ± 1.38 ms (1.9 MB) | 32.55x |
| `json-roundtrip` | `20` | 111.19 ± 6.49 ms (58.2 MB) | 20.25 ± 3.05 ms (13.5 MB) | 61.79 ± 2.74 ms (54.2 MB) | — | — | — |
| `regex-redux` | `20000` | 123.17 ± 15.14 ms (56.4 MB) | 23.22 ± 1.52 ms (15.9 MB) | 55.39 ± 3.11 ms (54.7 MB) | — | — | — |
| `http-throughput` | `200` | `FAIL (node:http unresolved)` | 93.40 ± 22.11 ms (38.2 MB) | 129.76 ± 27.97 ms (70.2 MB) | — | — | — |

As JSC JIT, sound-mode emit (`#819`), and AOT TypeScript (`#800`, `#815`) lanes land, re-running `bun run bench:compute` directly measures the progression toward C/Rust throughput on the same hardware.
