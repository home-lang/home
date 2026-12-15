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
| `home-run` (baseline VM) | 98.60 | 100.50 | 69.86 | 77.48 | 80 | 32.90 |
| `home-build --compile --bytecode` (legacy) | 108.63 | 138.93 | 73.94 | 80.27 | 90 | 32.90 |
| **`home compile --aot --trim` (`libhome-aot-rt`)** | **5.65** | **5.93** | **3.67** | **4.20** | **<10** | **0.03** |
| `node` (reference) | 67.13 | 69.48 | 41.75 | 88.23 | 70 | — |
| `bun run` (reference) | 16.15 | 17.04 | 11.25 | 23.05 | 0 | — |

**Verified AOT deltas vs legacy `home-build --compile --bytecode`:**

- **Memory footprint**: `73.94 MiB` → **`3.67 MiB`**(**−95.0%**, exceeding the ≥ 40% target)
- **CPU time**: `90 ms` → **`<10 ms`**(**−90%+**, exceeding the ≥ 40% target)
- **Cold startup (p50 / p95)**: `108.63 ms` → **`5.65 ms`** (**19.2× faster**, p95 **`5.93 ms`** vs `138.93 ms`)
- **Binary size**: `32.90 MiB` → **`0.03 MiB` (~34 KB)**(**−99.9%**, exceeding the ≥ 75% target)

### `cli_agent` (250 modules)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 46.83 | 94.24 | 79.53 | 87.14 | 30 | 32.90 |
| `home-build --compile --bytecode` (legacy) | 44.76 | 60.75 | 78.95 | 85.30 | 30 | 33.01 |
| `node` (reference) | 87.50 | 90.20 | 50.80 | 99.03 | 150 | — |
| `bun run` (reference) | 19.59 | 20.53 | 6.80 | 14.27 | 0 | — |

Raw telemetry is stored in [baseline.json](./baseline.json).
