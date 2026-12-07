#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="${1:---fast}"

echo "==> [1/4] Repo hygiene, lint, typecheck, and unit tests"
bun run check:dependencies
bun run check:docs-paths
bun run lint
bun --bun run typecheck
bun run test

echo "==> [2/4] TypeScript CLI compatibility suite ($MODE)"
if [ -x "./zig-out/bin/home-tsc" ]; then
  if [ "$MODE" = "--full" ]; then
    python3 scripts/run-ts-cli-compat.py
  else
    python3 scripts/run-ts-cli-compat.py --fast
  fi
else
  echo "note: zig-out/bin/home-tsc not built yet; build via: ./pantry/.bin/zig build home-tsc -Doptimize=ReleaseFast -Dhome-tsc-strip=true -Denable_jsc=false"
fi

echo "==> [3/4] Bun & Node.js runtime compatibility suite ($MODE)"
if [ -x "./zig-out/bin/home-tool" ]; then
  if [ "$MODE" = "--full" ]; then
    python3 scripts/run-bun-node-compat.py
  else
    python3 scripts/run-bun-node-compat.py --fast
  fi
else
  echo "note: zig-out/bin/home-tool not built yet; build via: ./scripts/build-zig-js.sh && ./pantry/.bin/zig build home-tool -Doptimize=ReleaseSafe"
fi

echo "==> [4/4] All enabled compatibility gates passed ($MODE)"
