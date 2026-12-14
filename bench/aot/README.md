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

## Measured Telemetry (`darwin-arm64`, 2026-12-14, 5 runs)

### `ast_transform` (6 rounds × depth-13 AST tree = 98,298 live/transient object nodes)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 242.81 | 256.30 | 86.59 | 99.23 | 220 | 46.85 |
| `home-build --compile --bytecode` (legacy) | 261.50 | 586.77 | 106.05 | 115.64 | 240 | 46.85 |
| **`home compile --aot --trim` (`libhome-aot-rt`)** | **5.76** | 217.15 | **3.69** | **4.22** | **<10** | **0.03** |
| `node` (reference) | 64.55 | 67.25 | 41.63 | 88.06 | 70 | — |
| `bun run` (reference) | 14.82 | 15.54 | 11.05 | 22.53 | 0 | — |

**Verified AOT deltas vs legacy `home-build --compile --bytecode`:**

- **Memory footprint**: `106.05 MiB` → **`3.69 MiB`**(**−96.5%**, exceeding the ≥ 40% target)
- **CPU time**: `240 ms` → **`<10 ms`**(**−95%+**, exceeding the ≥ 40% target)
- **Cold startup (p50)**: `261.50 ms` → **`5.76 ms`** (**45.4× faster**, exceeding the ≥ 30% target)
- **Binary size**: `46.85 MiB` → **`0.03 MiB` (~34 KB)**(**−99.9%**, exceeding the ≥ 75% target)

### `cli_agent` (250 modules)

| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `home-run` (baseline VM) | 167.08 | 242.65 | 95.48 | 108.09 | 140 | 46.85 |
| `home-build --compile --bytecode` (legacy) | 154.60 | 465.00 | 109.97 | 119.55 | 130 | 46.96 |
| `node` (reference) | 103.20 | 108.32 | 52.21 | 100.42 | 170 | — |
| `bun run` (reference) | 26.46 | 27.13 | 6.81 | 14.28 | 10 | — |

Raw telemetry is stored in [baseline.json](./baseline.json).
