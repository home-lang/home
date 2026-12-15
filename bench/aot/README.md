# Home AOT Telemetry & Benchmark Suite (`#1073`, `#1094`)

Reproducible multi-workload benchmark harness tracking Home's whole-program JS/TS AOT compiler (`#1070`) across startup latency, memory footprint (`footprint` / `VmRSS`), CPU time, and stripped binary size.

## Workloads

1. **`cli_agent`** (`workloads/cli_agent/generate.ts`): Synthetic Claude-Code-scale CLI/agent workload (250 modules, JSON-RPC parsing, 250 distinct RegExp matchers, typed event objects, state accumulation).
2. **`ast_transform`** (`workloads/ast_transform/workload.ts`): Object-graph and allocation-heavy recursive AST builder/evaluator exercising fixed-shape classes (`CompiledShape`/`AotObject`) and moving-nursery GC pressure (`AST_TRANSFORM_OK checksum=-2899659 rounds=6` verified byte-for-byte across AOT, Node, and Bun).

## Usage

```bash
node bench/aot/run.mjs --runs 5
node bench/aot/run.mjs --runs 7 --write-baseline
```

## Measured Telemetry (`darwin-arm64`, 2026-12-15, 5 runs after 1 warmup)

### `ast_transform` (6 rounds × depth-13 AST tree = 98,298 live/transient object nodes)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 103.81 | 105.15 | 83.02 | 91.13 | 90 | 32.90 |
| `home-build --compile --bytecode` (legacy) | 121.58 | 123.67 | 99.41 | 106.28 | 100 | 32.90 |
| **`home compile --aot --trim` (`libhome-aot-rt`)** | **5.74** | **6.38** | **3.67** | **4.20** | **<10** | **0.03** |
| `node` (reference) | 65.51 | 67.28 | 41.68 | 88.16 | 70 | — |
| `bun run` (reference) | 15.68 | 16.83 | 10.91 | 21.72 | 0 | — |

**Verified AOT deltas vs legacy `home-build --compile --bytecode`:**

- **Memory footprint**: `99.41 MiB` → **`3.67 MiB`**(**−96.3%**, exceeding the ≥ 40% target)
- **CPU time**: `100 ms` → **`<10 ms`**(**−90%+**, exceeding the ≥ 40% target)
- **Cold startup (p50 / p95)**: `121.58 ms` → **`5.74 ms`** (**21.2× faster**, p95 **`6.38 ms`** vs `123.67 ms`)
- **Binary size**: `32.90 MiB` → **`0.03 MiB` (~34 KB)**(**−99.9%**, exceeding the ≥ 75% target)

### `cli_agent` (250 modules)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 52.85 | 53.68 | 90.66 | 98.77 | 40 | 32.90 |
| `home-build --compile --bytecode` (legacy) | 58.87 | 59.18 | 103.75 | 110.66 | 40 | 33.01 |
| `node` (reference) | 79.43 | 85.42 | 51.32 | 99.58 | 130 | — |
| `bun run` (reference) | 17.60 | 18.94 | 6.63 | 14.09 | 0 | — |

Raw telemetry is stored in [baseline.json](./baseline.json).
