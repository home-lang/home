#!/usr/bin/env bash
# Regenerate live Node.js compatibility status percentages in docs/docs/PARITY-NODE.md,
# docs/docs/COMPATIBILITY_STATUS.md, and docs/compatibility-status.json, with optional
# upstream suite measurement, git commit/push, and BunPress production docs deploy.
#
# Usage:
#   ./scripts/publish-compat-docs.sh                # Fast surface refresh + regenerate docs
#   ./scripts/publish-compat-docs.sh --run-tests    # Run upstream Node.js suites (--workers 2) + regenerate docs
#   ./scripts/publish-compat-docs.sh --push         # Commit & push docs update to origin/main
#   ./scripts/publish-compat-docs.sh --deploy       # Also deploy docs site via ts-cloud
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RUN_TESTS=0
DO_PUSH=0
DO_DEPLOY=0
WORKERS="${HOME_COMPAT_WORKERS:-2}"
SUITES="${HOME_COMPAT_SUITES:-node_parallel,node_sequential,bun_node}"

for arg in "$@"; do
  case "$arg" in
    --run-tests) RUN_TESTS=1 ;;
    --push) DO_PUSH=1 ;;
    --deploy) DO_DEPLOY=1 ;;
    --workers=*) WORKERS="${arg#--workers=}" ;;
    --suites=*) SUITES="${arg#--suites=}" ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

if [ "$RUN_TESTS" = "1" ]; then
  if [ ! -x "$ROOT/zig-out/bin/home" ]; then
    echo "error: zig-out/bin/home not found; build with ./scripts/build-zig-js.sh && zig build home -Doptimize=ReleaseSafe -j2" >&2
    exit 1
  fi
  python3 "$ROOT/scripts/run-upstream-compat-suite.py" \
    --suites "$SUITES" \
    --workers "$WORKERS" \
    --timeout 6 \
    --json-out docs/compatibility-status.json \
    --md-out docs/docs/COMPATIBILITY_STATUS.md \
    --node-md-out docs/docs/PARITY-NODE.md
else
  python3 "$ROOT/scripts/run-upstream-compat-suite.py" \
    --surface-only \
    --json-out docs/compatibility-status.json \
    --md-out docs/docs/COMPATIBILITY_STATUS.md \
    --node-md-out docs/docs/PARITY-NODE.md
fi

if command -v bun >/dev/null 2>&1; then
  bun "$ROOT/scripts/check-docs-paths.mjs"
fi

if [ "$DO_PUSH" = "1" ]; then
  GIT_BIN="/usr/bin/git"
  [ -x "$GIT_BIN" ] || GIT_BIN="$(command -v git)"
  if ! "$GIT_BIN" diff --quiet -- docs/compatibility-status.json docs/docs/COMPATIBILITY_STATUS.md docs/docs/PARITY-NODE.md; then
    PCT=$(python3 -c 'import json; r=json.load(open("docs/compatibility-status.json")); s=r.get("suites",{}); p=sum(s.get(k,{}).get("passed",0) for k in ("node_parallel","node_sequential","bun_node")); sk=sum(s.get(k,{}).get("skipped",0) for k in ("node_parallel","node_sequential","bun_node")); t=sum(s.get(k,{}).get("total",0) for k in ("node_parallel","node_sequential","bun_node")); rn=t-sk; sf=(r.get("node_api_surface") or {}).get("surface_pct"); print(f"{100.0*p/rn:.1f}% runnable tests, {sf:.1f}% API surface" if rn and sf else "updated")')
    HOME_SKIP_COMPAT_HOOK=1 "$GIT_BIN" commit -m "docs(compat): update live Node.js compatibility status (${PCT})" -- docs/compatibility-status.json docs/docs/COMPATIBILITY_STATUS.md docs/docs/PARITY-NODE.md
    HOME_SKIP_CI_LIVENESS=1 "$GIT_BIN" push origin main
  else
    echo "No compatibility docs diff to commit."
  fi
fi

if [ "$DO_DEPLOY" = "1" ]; then
  bunx --bun @stacksjs/ts-cloud@0.7.125 deploy --env production --yes
  bun "$ROOT/scripts/check-docs-metadata.mjs" ./dist/docs/.bunpress
fi
