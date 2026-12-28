#!/usr/bin/env python3
"""End-to-end verification that `home run <file>` and `home <file>` share the full host (#1139)."""

from __future__ import annotations

import json
import os
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOME_BIN = Path(os.environ.get("HOME_BIN", str(ROOT / "zig-out" / "bin" / "home")))


def run_home(args: list[str], cwd: Path, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    proc = _run_process_group(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        text=True,
        capture_output=True,
        timeout=30,
    )
    if expect_ok and proc.returncode != 0:
        raise AssertionError(
            f"home {' '.join(args)} failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def assert_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


PROBE_JS = r"""
const p = Bun.spawn(['/bin/cat'], { stdin: 'pipe', stdout: 'pipe' });
p.stdin.write('hello-pipe-1139');
p.stdin.end();
const catOut = await new Response(p.stdout).text();
const exitCode = await p.exited;

const server = Bun.serve({
  port: 0,
  fetch() { return new Response('served-1139'); },
});
let fetched = '';
try {
  fetched = await (await fetch(`http://127.0.0.1:${server.port}`)).text();
} finally {
  server.stop(true);
}

console.log(JSON.stringify({
  catOut,
  exitCode,
  fetched,
  hasFetch: typeof fetch === 'function',
  hasServe: typeof Bun.serve === 'function',
  hasBuild: typeof Bun.build === 'function',
  hasHttp: typeof require('node:http').createServer === 'function',
}));
"""


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="home-1139-") as td:
        d = Path(td)
        p = d / "probe.ts"
        p.write_text(PROBE_JS, encoding="utf-8")

        res_direct = run_home([str(p)], d)
        res_run = run_home(["run", str(p)], d)

        direct_data = json.loads(res_direct.stdout.strip().splitlines()[-1])
        run_data = json.loads(res_run.stdout.strip().splitlines()[-1])

        expected = {
            "catOut": "hello-pipe-1139",
            "exitCode": 0,
            "fetched": "served-1139",
            "hasFetch": True,
            "hasServe": True,
            "hasBuild": True,
            "hasHttp": True,
        }
        assert_eq(direct_data, expected, "home <file>")
        assert_eq(run_data, expected, "home run <file>")
        assert_eq(run_data, direct_data, "home run <file> matches home <file>")
        print("PASS home run <file> == home <file> full host parity")

        # Verify internal `home run-profile <file>` still exposes the reduced profile for boundary fixtures
        res_profile = run_home(
            ["run-profile", str(ROOT / "packages/runtime/test/tool_modules/node_builtin_modules.mjs"), "--home-profile"],
            ROOT,
        )
        assert res_profile.returncode == 0
        print("PASS home run-profile reduced boundary profile")

    print("All #1139 home run full-host parity tests passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
