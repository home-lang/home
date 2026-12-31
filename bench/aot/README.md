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

## Measured Telemetry (`darwin-arm64`, 2026-12-30, 7 runs after 1 warmup)

Both workloads compile the unmodified TypeScript source directly through `home compile <entry> --aot --trim` with byte-identical checksums across all variants.

### `ast_transform` (6 rounds × depth-13 AST tree = 98,298 live/transient object nodes)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 72.55 | 79.29 | 19.33 | 30.52 | 50 | 22.59 |
| `home-build --compile --bytecode` (legacy) | 82.87 | 96.30 | 18.42 | 28.58 | 60 | 22.59 |
| **`home compile --aot --trim`** | **6.66** | **9.36** | **7.16** | **7.75** | **<10** | **0.10** |
| `node` (reference) | 194.16 | 537.49 | 41.71 | 88.27 | 90 | — |
| `bun run` (reference) | 30.05 | 79.54 | 11.11 | 22.94 | 20 | — |

### `cli_agent` (250 modules)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 79.52 | 93.89 | 20.49 | 32.30 | 60 | 22.59 |
| `home-build --compile --bytecode` (legacy) | 63.79 | 86.25 | 16.30 | 26.67 | 40 | 22.69 |
| **`home compile --aot --trim`** | **10.75** | **13.42** | **1.50** | **2.27** | **<10** | **0.25** |
| `node` (reference) | 140.97 | 174.38 | 51.33 | 99.69 | 200 | — |
| `bun run` (reference) | 39.92 | 44.14 | 6.78 | 14.30 | 20 | — |

**Verified AOT deltas vs legacy `home-build --compile --bytecode`:**

- **Cold startup (p50)**: `82.87 ms` → **`6.66 ms`** (**12.4× faster**) on `ast_transform`; `63.79 ms` → **`10.75 ms`** (**5.9× faster**) on `cli_agent`
- **Memory footprint**: `18.42 MiB` → **`7.16 MiB`** (**−61.1%**) on `ast_transform`; `16.30 MiB` → **`1.50 MiB`** (**−90.8%**) on `cli_agent`
- **Binary size**: `22.59 MiB` → **`0.10 MiB`** (**−99.6%**) on `ast_transform`; `22.69 MiB` → **`0.25 MiB`** (**−98.9%**) on `cli_agent`

Raw telemetry is stored in [baseline.json](./baseline.json).
