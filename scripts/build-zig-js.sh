#!/usr/bin/env bash
# Build the Pantry-installed zig-js static archive (libzig-js.a) for the unified `home` binary.
#
# Resolves the zig-js source tree from:
#   1. $HOME_ZIG_JS_ROOT (if set)
#   2. ./pantry/zig-js (installed via `pantry install` from pantry.json's "zig" section)
#   3. $HOME/Code/Libraries/zig-js (local developer checkout fallback)
#
# Uses the pinned Zig 0.18 toolchain (installed via Pantry) required by zig-js.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ZIG_018_VERSION="${HOME_ZIG_018_VERSION:-0.18.0-dev.146+35accc06e}"
OPTIMIZE="${HOME_ZIG_JS_OPTIMIZE:-ReleaseSafe}"

if [[ -n "${HOME_ZIG_JS_ROOT:-}" ]]; then
  ZIG_JS_ROOT="$HOME_ZIG_JS_ROOT"
elif [[ -f "$ROOT/pantry/zig-js/build.zig" ]]; then
  ZIG_JS_ROOT="$ROOT/pantry/zig-js"
elif [[ -f "$HOME/Code/Libraries/zig-js/build.zig" ]]; then
  ZIG_JS_ROOT="$HOME/Code/Libraries/zig-js"
else
  echo "error: zig-js not found; run 'pantry install' first" >&2
  exit 1
fi

# Locate a Zig 0.18 compiler: explicit env, existing local Pantry install, or install via Pantry.
ZIG_BIN="${HOME_ZIG_018_BIN:-}"
if [[ -z "$ZIG_BIN" ]]; then
  TOOL_DIR="$ROOT/.pantry-zig-018"
  if [[ -x "$TOOL_DIR/pantry/.bin/zig" ]] && "$TOOL_DIR/pantry/.bin/zig" version 2>/dev/null | grep -q "^0\.18\."; then
    ZIG_BIN="$TOOL_DIR/pantry/.bin/zig"
  elif command -v zig >/dev/null 2>&1 && zig version 2>/dev/null | grep -q "^0\.18\."; then
    ZIG_BIN="$(command -v zig)"
  else
    mkdir -p "$TOOL_DIR"
    printf '{"name":"home-zig-018-toolchain","private":true,"dependencies":{"ziglang.org":"%s"}}\n' "$ZIG_018_VERSION" > "$TOOL_DIR/pantry.json"
    (cd "$TOOL_DIR" && pantry install)
    ZIG_BIN="$TOOL_DIR/pantry/.bin/zig"
  fi
fi

echo "==> Building zig-js ($ZIG_JS_ROOT) with $("$ZIG_BIN" version) [-Doptimize=$OPTIMIZE]"
(
  cd "$ZIG_JS_ROOT"
  "$ZIG_BIN" build home-tool-bootstrap -Doptimize="$OPTIMIZE" "$@"
)

ARCHIVE="$ZIG_JS_ROOT/zig-out/lib/libzig-js.a"
if [[ ! -f "$ARCHIVE" ]]; then
  echo "error: expected archive missing after build: $ARCHIVE" >&2
  exit 1
fi
echo "==> Ready: $ARCHIVE"
