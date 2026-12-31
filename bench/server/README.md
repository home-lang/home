# Compiled HTTP Server Benchmark Suite

Same-machine cold-start, binary-size, peak RSS, and HTTP throughput benchmark for minimal compiled HTTP `/health` servers (`#794`).

## Lanes

- `home-aot`: `home compile server.mjs --aot --trim`
- `home-compile`: `home build server.mjs --compile`
- `home-bytecode`: `home build server.mjs --compile --bytecode`
- `bun-compile`: `bun build server.mjs --compile`
- `node`: `node server.mjs`
- `deno-compile`: `deno compile --allow-net --allow-env server.mjs`
- `c`: `clang -O3 -DNDEBUG c/server.c` (minimal loopback HTTP/1.1 baseline)
- `rust`: `rustc -C opt-level=3 rust/server.rs` (zero-crate `std::net::TcpListener` baseline)

## Running

```bash
# Default: 5 cold-start spawns, 500 requests @ concurrency 8
bun run bench:server

# Custom parameters + JSON evidence artifact
bun run bench:server -- --cold-runs 5 --requests 1000 --concurrency 16 --json bench/server/results/latest.json
```

## Methodology

- **Cold start**: measures wall-clock time from `spawn()` to first verified `HTTP 200 {"ok":true}` response on `/health`, taking the median across `--cold-runs` fresh process launches.
- **Peak RSS**: sampled via `ps -o rss=` against the live server PID under load.
- **Binary size**: exact on-disk size (`statSync`) of the compiled executable.
- **Process cleanup**: every server runs in its own process group (`detached: true`) and is reaped with `SIGKILL` on its process group in `finally:`.
- **CI publishing**: `.github/workflows/server-bench.yml` runs on `release: published` and `workflow_dispatch`, uploading both Markdown and JSON artifacts.

## Sample Baseline (`--cold-runs 5 --requests 500 --concurrency 8`)

Measured on **Apple M3 Pro (11 cores)**, `darwin 27.2.0 (arm64)`, 2026-12-30:

| Lane | Version | Binary Size | Cold Start (median) | Throughput | Peak RSS |
| --- | --- | --- | --- | --- | --- |
| **Home `--aot`** | `1.4.0` (`ts_aot`) | **0.07 MB** | **2.98 ms** | **6614 req/s** | **1.8 MB** |
| Bun `--compile` | `1.4.4` | 85.03 MB | 24.53 ms | 4288 req/s | 33.5 MB |
| Node.js | `v26.13.1` | runtime | 69.56 ms | 621 req/s | 69.3 MB |
| C (`-O3`) | `clang 21.1.8` | 0.03 MB | 2.81 ms | 1198 req/s | 1.7 MB |
| Rust (`-O`) | `rustc 1.98.1` | 0.47 MB | 2.87 ms | 5826 req/s | 1.9 MB |

Historical 2026-12-15 baseline (prior to `home-aot`): Home `--compile` (`32.90 MB`, `24.01 ms`, `8232 req/s`, `44.8 MB` RSS) and Home `--compile --bytecode` (`32.90 MB`, `24.34 ms`, `8606 req/s`, `45.0 MB` RSS).
