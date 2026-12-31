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

## Full-Scale AOT Baseline (`--rounds 5 --warmup 1 --runtimes home-aot,bun,node,c,rust`)

Measured on **Apple M3 Pro (11 cores)**, `darwin 27.2.0 (arm64)`, 2026-12-30, compiling each unmodified `.mjs` kernel with `home compile <kernel>.mjs --aot --trim`:

- `home-aot`: `1.4.0` (`home compile --aot --trim` with `ReleaseFast` `libhome-aot-rt`)
- `bun`: `1.4.4`
- `node`: `v26.13.1`
- `c`: `clang 21.1.8 (-O3 -ffp-contract=off)`
- `rust`: `rustc 1.98.1 (-C opt-level=3)`

| Kernel | Scale | Home (`home-aot`) | Bun | Node.js | C (`-O3`) | Rust (`-O`) | Home vs C |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `nbody` | `500000` | **26.71 ± 0.41 ms** (1.7 MB) | 49.17 ± 17.02 ms (18.8 MB) | 76.93 ± 6.83 ms (59.0 MB) | 21.90 ± 0.58 ms (1.7 MB) | 17.61 ± 0.93 ms (1.9 MB) | **1.22x** |
| `fannkuch-redux` | `10` | **203.34 ± 16.58 ms** (1.7 MB) | 186.53 ± 48.68 ms (20.5 MB) | 273.56 ± 62.06 ms (57.1 MB) | 203.98 ± 8.26 ms (1.7 MB) | 171.69 ± 15.23 ms (1.8 MB) | **1.00x** |
| `binary-trees` | `15` | **94.19 ± 4.58 ms** (297.9 MB) | 64.86 ± 49.31 ms (33.7 MB) | 122.11 ± 359.18 ms (81.6 MB) | 88.46 ± 2.62 ms (3.7 MB) | 106.10 ± 4.22 ms (3.9 MB) | **1.06x** |
| `spectral-norm` | `1000` | **63.84 ± 3.16 ms** (1.8 MB) | 84.41 ± 2.95 ms (19.2 MB) | 135.12 ± 155.24 ms (58.6 MB) | 33.15 ± 0.91 ms (1.7 MB) | 33.28 ± 1.20 ms (1.9 MB) | **1.93x** |
| `mandelbrot` | `1600` | **170.50 ± 7.07 ms** (1.7 MB) | 272.77 ± 34.64 ms (18.6 MB) | 257.95 ± 53.98 ms (58.9 MB) | 141.27 ± 3.74 ms (1.7 MB) | 143.98 ± 12.95 ms (1.8 MB) | **1.21x** |
| `json-roundtrip` | `200` | **37.82 ± 8.92 ms** (81.9 MB) | 76.51 ± 60.92 ms (21.0 MB) | 100.20 ± 25.96 ms (56.4 MB) | — | — | — |
| `regex-redux` | `200000` | **16.20 ± 3.16 ms** (21.5 MB) | 66.90 ± 31.05 ms (23.1 MB) | 97.44 ± 48.19 ms (66.9 MB) | — | — | — |

## Historical Quick-Scale Baseline (`--quick --rounds 3 --warmup 1`)

Measured on **Apple M3 Pro (11 cores)**, `darwin 27.2.0 (arm64)`, 2026-12-15:

- `home`: `1.4.0` (`zig-js` runtime build)
- `bun`: `1.4.4`
- `node`: `v26.13.1`
- `c`: `clang 21.1.8 (-O3 -ffp-contract=off)`
- `rust`: `rustc 1.98.1 (-C opt-level=3)`

| Kernel | Scale | Home (`home`) | Bun | Node.js | C (`-O3`) | Rust (`-O`) | Home vs C |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `nbody` | `5000` | 64.56 ± 9.21 ms (52.1 MB) | 13.68 ± 0.91 ms (14.4 MB) | 40.54 ± 2.03 ms (58.6 MB) | 3.97 ± 0.18 ms (1.7 MB) | 3.48 ± 0.28 ms (1.9 MB) | 16.26x |
| `fannkuch-redux` | `7` | 44.65 ± 12.78 ms (52.2 MB) | 13.01 ± 1.05 ms (15.0 MB) | 38.75 ± 1.81 ms (57.1 MB) | 4.35 ± 0.25 ms (1.7 MB) | 3.69 ± 0.40 ms (1.8 MB) | 10.26x |
| `binary-trees` | `10` | 63.92 ± 6.59 ms (64.3 MB) | 13.77 ± 1.14 ms (21.8 MB) | 40.62 ± 1.00 ms (58.0 MB) | 5.63 ± 0.35 ms (1.8 MB) | 5.51 ± 0.09 ms (2.0 MB) | 11.35x |
| `spectral-norm` | `100` | 97.15 ± 7.38 ms (52.2 MB) | 14.33 ± 1.97 ms (17.4 MB) | 41.54 ± 1.25 ms (59.0 MB) | 4.14 ± 0.20 ms (1.7 MB) | 3.85 ± 0.21 ms (1.9 MB) | 23.47x |
| `mandelbrot` | `200` | 150.51 ± 5.21 ms (52.2 MB) | 16.47 ± 0.51 ms (18.5 MB) | 41.19 ± 0.44 ms (58.3 MB) | 5.57 ± 0.31 ms (1.7 MB) | 5.59 ± 0.22 ms (1.8 MB) | 27.02x |
| `json-roundtrip` | `20` | **34.23 ± 0.10 ms** (57.4 MB) | 13.92 ± 0.50 ms (13.5 MB) | 40.79 ± 0.39 ms (54.3 MB) | — | — | — |
| `regex-redux` | `20000` | **35.36 ± 0.36 ms** (55.0 MB) | 13.28 ± 0.08 ms (15.8 MB) | 39.57 ± 0.54 ms (54.7 MB) | — | — | — |
| `http-throughput` | `200` | `FAIL (node:http unresolved in home run profile)` | 40.13 ± 1.35 ms (37.8 MB) | 71.91 ± 0.54 ms (70.1 MB) | — | — | — |

As JSC JIT, sound-mode emit (`#819`), and AOT TypeScript (`#800`, `#815`) lanes land, re-running `bun run bench:compute` directly measures the progression toward C/Rust throughput on the same hardware.
