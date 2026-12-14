#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
fake="$root/scripts/tests/fixtures/runtime-capability-fake.sh"
runner="$root/scripts/runtime-regression.sh"

check() {
    local mode="$1" expected_status="$2" expected_text="$3" output status
    if output="$(HOME_BIN="$fake" HOME_FAKE_MODE="$mode" bash "$runner" 2>&1)"; then
        status=0
    else
        status=$?
    fi
    if [[ "$status" -ne "$expected_status" || "$output" != *"$expected_text"* ]]; then
        printf 'mode=%s: expected status %s and %s; got status %s and output:\n%s\n' \
            "$mode" "$expected_status" "$expected_text" "$status" "$output" >&2
        exit 1
    fi
}

check query-fail 1 'native VM capability query failed'
check disabled 0 'non-JSC build; skipping'
check invalid-response 1 'invalid native VM capability response'
check probe-fail 1 'native VM probe failed'
check probe-no-marker 1 'native VM probe returned no success marker'
check probe-marker-then-fail 1 'native VM probe failed'

if output="$(HOME_BIN="$root/scripts/tests/fixtures/not-a-binary" bash "$runner" 2>&1)"; then
    printf 'nonexistent explicit HOME_BIN was incorrectly accepted:\n%s\n' "$output" >&2
    exit 1
fi
if [[ "$output" != *'explicit HOME_BIN is not executable'* ]]; then
    printf 'nonexistent explicit HOME_BIN reported the wrong failure:\n%s\n' "$output" >&2
    exit 1
fi

# Guard #809: every runtime test must assert Home execPath, no developer paths
# remain in src/main.zig, and a failing `bun` on PATH cannot affect the runner.
python3 - "$root" <<'PY'
import glob, os, re, sys
root = sys.argv[1]
files = sorted(glob.glob(os.path.join(root, "tests", "runtime", "*.test.mjs")))
assert files, "expected tests/runtime/*.test.mjs files"
pat = re.compile(r"execPath.*home|home.*execPath|HOME_RUNTIME_EXPECTED_BIN", re.I)
missing = [os.path.relpath(f, root) for f in files if not pat.search(open(f, encoding="utf-8").read())]
assert not missing, f"runtime tests missing Home execPath assertion: {missing}"
main_src = open(os.path.join(root, "src", "main.zig"), encoding="utf-8").read()
assert "/Users/chris" not in main_src, "hardcoded developer path found in src/main.zig"
PY

fake_bun_dir="$(mktemp -d -t home-fake-bun.XXXXXX)"
trap 'rm -rf "$fake_bun_dir"' EXIT
printf '#!/bin/sh\necho "unexpected bun fallback" >&2\nexit 1\n' > "$fake_bun_dir/bun"
chmod +x "$fake_bun_dir/bun"
if ! PATH="$fake_bun_dir:$PATH" HOME_BIN="$fake" HOME_FAKE_MODE=disabled bash "$runner" >/dev/null 2>&1; then
    printf 'runtime-regression failed when a failing fake bun was placed on PATH\n' >&2
    exit 1
fi

printf 'runtime-regression capability controls passed\n'
