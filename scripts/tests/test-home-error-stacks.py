#!/usr/bin/env python3
"""End-to-end verification suite for source-mapped error stacks (#1147)."""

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


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def test_cjs_ts_stacks_and_prepare_stack_trace() -> None:
    src = (
        "interface Foo {\n"                     # line 1
        "  a: number;\n"                        # line 2
        "  b: string;\n"                        # line 3
        "  c: boolean;\n"                       # line 4
        "}\n"                                   # line 5
        "\n"                                    # line 6
        "type Bar = {\n"                        # line 7
        "  x: Foo;\n"                           # line 8
        "  y: number;\n"                        # line 9
        "};\n"                                  # line 10
        "\n"                                    # line 11
        "function boom(v: Bar): number {\n"     # line 12
        "  const err = new Error('hello-1147');\n"  # line 13
        "  const stack = err.stack;\n"          # line 14
        "  const inspected = Bun.inspect(err);\n"   # line 15
        "  console.trace('TRACE-1147');\n"      # line 16
        "  let prepared: any = null;\n"         # line 17
        "  Error.prepareStackTrace = (_e, sites) => {\n"  # line 18
        "    prepared = sites.map((s: any) => ({\n"       # line 19
        "      fn: s.getFunctionName(),\n"      # line 20
        "      file: s.getFileName(),\n"        # line 21
        "      line: s.getLineNumber(),\n"      # line 22
        "      col: s.getColumnNumber(),\n"     # line 23
        "    }));\n"                            # line 24
        "    return 'CUSTOM';\n"                # line 25
        "  };\n"                                # line 26
        "  const e2 = new Error('prep-1147');\n" # line 27
        "  const prepStack = e2.stack;\n"       # line 28
        "  Error.prepareStackTrace = undefined;\n"  # line 29
        "  console.log(JSON.stringify({ stack, inspected, prepStack, prepared }));\n"  # line 30
        "  return v.y;\n"                       # line 31
        "}\n"                                   # line 32
        "\n"                                    # line 33
        "boom({ x: { a: 1, b: 's', c: true }, y: 2 });\n"  # line 34
    )
    with tempfile.TemporaryDirectory(prefix="home-1147-cjs-") as td:
        p = Path(td) / "main.ts"
        p.write_text(src, encoding="utf-8")
        res = run_home(["run", str(p)], Path(td))
        data = json.loads(res.stdout.strip().splitlines()[-1])

        stack = data["stack"]
        assert_true("?home-emitted" not in stack, f"stack still contains ?home-emitted:\n{stack}")
        assert_true(f"{p.name}:13:" in stack, f"expected line 13 in stack:\n{stack}")
        assert_true(f"{p.name}:34:" in stack, f"expected line 34 in stack:\n{stack}")

        # Bun.inspect(err) includes mapped source excerpt!
        inspected = data["inspected"]
        assert_true("?home-emitted" not in inspected, f"inspected contains ?home-emitted:\n{inspected}")
        assert_true("13 |   const err = new Error('hello-1147');" in inspected, f"expected source excerpt in Bun.inspect(err):\n{inspected}")
        assert_true("^" in inspected, f"expected caret in Bun.inspect(err):\n{inspected}")

        # Error.prepareStackTrace received mapped CallSites
        assert_true(data["prepStack"] == "CUSTOM", f"unexpected prepStack: {data['prepStack']!r}")
        prep_boom = [s for s in data["prepared"] if s["fn"] == "boom"]
        assert_true(len(prep_boom) >= 1, f"missing boom callsite: {data['prepared']!r}")
        assert_true(prep_boom[0]["file"].endswith("main.ts") and "?home-emitted" not in prep_boom[0]["file"], f"bad file: {prep_boom[0]!r}")
        assert_true(prep_boom[0]["line"] == 27, f"expected line 27 in prepareStackTrace, got {prep_boom[0]!r}")

        # console.trace prints Trace: header and mapped line 16
        assert_true("Trace: TRACE-1147" in res.stderr, f"expected Trace header in stderr:\n{res.stderr}")
        assert_true("?home-emitted" not in res.stderr, f"trace stderr contains ?home-emitted:\n{res.stderr}")
        assert_true(f"{p.name}:16:" in res.stderr, f"expected line 16 in trace stderr:\n{res.stderr}")


def test_esm_ts_and_uncaught_error() -> None:
    src = (
        "export interface Config {\n"           # line 1
        "  host: string;\n"                     # line 2
        "  port: number;\n"                     # line 3
        "  tls: boolean;\n"                     # line 4
        "}\n"                                   # line 5
        "\n"                                    # line 6
        "export function failNow(cfg: Config): never {\n"  # line 7
        "  throw new TypeError('esm-uncaught-' + cfg.host);\n"  # line 8
        "}\n"                                   # line 9
        "\n"                                    # line 10
        "failNow({ host: 'local', port: 80, tls: false });\n"   # line 11
    )
    with tempfile.TemporaryDirectory(prefix="home-1147-esm-") as td:
        p = Path(td) / "esm_entry.ts"
        p.write_text(src, encoding="utf-8")
        res = run_home(["run", str(p)], Path(td), expect_ok=False)
        assert_true(res.returncode != 0, "expected non-zero exit for uncaught error")
        assert_true("TypeError: esm-uncaught-local" in res.stderr, f"missing error message:\n{res.stderr}")
        assert_true("?home-emitted" not in res.stderr, f"uncaught stderr contains ?home-emitted:\n{res.stderr}")
        assert_true(f"{p.name}:8:" in res.stderr, f"expected mapped line 8 in uncaught stderr:\n{res.stderr}")
        assert_true(f"{p.name}:11:" in res.stderr, f"expected mapped line 11 in uncaught stderr:\n{res.stderr}")


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1
    for fn in (test_cjs_ts_stacks_and_prepare_stack_trace, test_esm_ts_and_uncaught_error):
        fn()
        print(f"PASS {fn.__name__}")
    print("All #1147 source-mapped error stack suites passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
